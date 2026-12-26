// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation

/// Per-member cause of a failed atomic batch, distinct from a peer that was
/// not applied because of another member's failure.
public enum GroupMemberFailure: Codable, Equatable, Sendable {
    case conflict(WriteConflict)
    case abortedPeer
}

/// An exact native atomic disposition. An uncertain/malformed response must
/// throw, never report either definitive success or rejection.
public enum AtomicGroupCommitResult: Sendable {
    case committed([ConfirmedRecord])
    case rejected([RecordID: GroupMemberFailure])
}

public extension CloudAtomicWriteBackend {
    /// Native implementation uses the existing one-request atomic SDK path.
    /// An injected backend may implement this typed boundary with its own
    /// genuine authoritative metadata, as with the singleton save transport.
    func commitGroup(saving: [RecordSaveRequest], scope: CacheScope) async throws -> AtomicGroupCommitResult {
        guard (2...CloudKitCache.maximumBatch).contains(saving.count),
              Set(saving.map(\.draft.id)).count == saving.count else { throw CacheError.invalidRecord }
        for request in saving { try request.draft.validate(in:scope) }
        do {
            let response = try await modifyRecords(saving:saving,deleting:[],scope:scope)
            return try classifyAtomicGroupResponse(response,requests:saving,scope:scope)
        } catch let error as CKError {
            guard let failures = classifyAtomicGroupError(error, ids:Set(saving.map(\.draft.id))) else { throw error }
            return .rejected(failures)
        }
    }
}

/// Recognize only definitive CAS errors and atomic aborted peers. Do not
/// infer a specific cause from a top-level error without record identity.
private func rejection(_ error: Error) -> GroupMemberFailure? {
    guard let code = (error as? CKError)?.code else { return nil }
    switch code {
    case .serverRecordChanged: return .conflict(.conditionalSaveRejected)
    case .unknownItem: return .conflict(.remoteDeleted)
    case .batchRequestFailed: return .abortedPeer
    default: return nil
    }
}

private func hasCause(_ failures: [RecordID: GroupMemberFailure]) -> Bool {
    failures.values.contains { if case .conflict = $0 { return true }; return false }
}

func classifyAtomicGroupError(_ error: CKError, ids: Set<RecordID>) -> [RecordID: GroupMemberFailure]? {
    if case .conflict? = rejection(error) { return [:] }
    guard error.code == .partialFailure, let details = error.partialErrorsByItemID else { return nil }
    var failures: [RecordID: GroupMemberFailure] = [:]
    for (key,value) in details {
        guard let nativeID = key.base as? CKRecord.ID, let cause = rejection(value) else { return nil }
        let id = RecordID(nativeID)
        guard ids.contains(id), failures.updateValue(cause,forKey:id) == nil else { return nil }
    }
    return hasCause(failures) ? failures : nil
}

func classifyAtomicGroupResponse(_ response: NativeRecordModificationResult, requests: [RecordSaveRequest],
                                 scope: CacheScope) throws -> AtomicGroupCommitResult {
    guard response.deleteResults.isEmpty, Set(response.saveResults.keys.map(RecordID.init)) == Set(requests.map(\.draft.id)),
          response.saveResults.count == requests.count else { throw CacheError.unconfirmedRemoteWrite }
    var snapshots: [ConfirmedRecord] = [], failures: [RecordID: GroupMemberFailure] = [:]
    for (key,value) in response.saveResults {
        let id = RecordID(key)
        switch value {
        case .success(let record):
            guard RecordID(record.recordID) == id else { throw CacheError.unconfirmedRemoteWrite }
            let snapshot = try RecordSnapshot(cloudKitRecord:record,completeness:.complete)
            snapshots.append(.init(snapshot:snapshot,completeness:.complete))
        case .failure(let error):
            guard let cause = rejection(error) else { throw CacheError.unconfirmedRemoteWrite }
            failures[id] = cause
        }
    }
    if snapshots.isEmpty, failures.count == requests.count, hasCause(failures) { return .rejected(failures) }
    guard failures.isEmpty else { throw CacheError.unconfirmedRemoteWrite }
    try validateAtomicGroupAcknowledgement(snapshots,requests:requests,scope:scope)
    return .committed(snapshots)
}

/// Also validate injected typed transport responses before publishing any
/// member or resolving any successor. Every existing tag must advance,
/// including members whose user fields were unchanged.
func validateAtomicGroupAcknowledgement(_ confirmations:[ConfirmedRecord],requests:[RecordSaveRequest],scope:CacheScope) throws {
    guard confirmations.count == requests.count else { throw CacheError.unconfirmedRemoteWrite }
    var byID: [RecordID: RecordSnapshot] = [:]
    for confirmation in confirmations {
        guard confirmation.completeness == .complete, confirmation.snapshot.changeTag != nil,
              byID.updateValue(confirmation.snapshot,forKey:confirmation.snapshot.id) == nil else { throw CacheError.unconfirmedRemoteWrite }
        try confirmation.snapshot.validate(in:scope)
    }
    for request in requests {
        guard let value = byID[request.draft.id], request.draft.matches(value), let tag = value.changeTag else { throw CacheError.unconfirmedRemoteWrite }
        if case .existing(let original) = request.base {
            guard let before = original.changeTag, !sameBytes(tag,before) else { throw CacheError.unconfirmedRemoteWrite }
        }
    }
}
