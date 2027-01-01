// SPDX-License-Identifier: Apache-2.0
import Foundation
import CloudKit

public enum LocalWriteMode: Sendable { case disabled, enabled }

/// Complete absolute user-field value. Do not pass a desiredKeys projection.
/// Missing fields explicitly mean absent; unsupported fields must not be dropped.
public struct RecordDraft: Codable, Equatable, Sendable {
    public let id: RecordID
    public let recordType: String
    public let fields: [String: RecordValue]

    public init(id: RecordID, recordType: String, fields: [String: RecordValue]) {
        self.id = id; self.recordType = recordType; self.fields = fields
    }

    public init(snapshot: RecordSnapshot) {
        self.init(id: snapshot.id, recordType: snapshot.recordType, fields: snapshot.fields)
    }

    func validate(in scope: CacheScope) throws {
        guard !recordType.lowercased().hasPrefix("cloudkit."), recordType != "Users" else {
            throw CacheError.unsupportedWrite
        }
        try RecordSnapshot(id: id, recordType: recordType, fields: fields).validate(in: scope)
    }

    func matches(_ snapshot: RecordSnapshot) -> Bool {
        guard id == snapshot.id, sameBytes(recordType, snapshot.recordType), fields.count == snapshot.fields.count else { return false }
        for (key, value) in fields {
            guard let pair = snapshot.fields.first(where: { sameBytes($0.key, key) }) else { return false }
            switch (value, pair.value) {
            case (.string(let a), .string(let b)): guard sameBytes(a,b) else { return false }
            default: guard value == pair.value else { return false }
            }
        }
        return true
    }
}

/// Original authoritative server version (and system fields), or explicit
/// confirmed absence. The transport must use a conditional save, not an upsert
/// policy that overrides newer server versions.
public enum SaveBase: Codable, Equatable, Sendable {
    case existing(RecordSnapshot)
    case confirmedAbsent
}

public struct RecordSaveRequest: Equatable, Sendable {
    public let revision: UUID
    public let draft: RecordDraft
    public let base: SaveBase
}

/// A backend's successful result must be the complete server-confirmed record.
/// Backend errors may be ambiguous; the cache never assumes an error proves
/// the operation was not committed. CAS conflicts are explicit.
public protocol CloudWriteBackend: CloudRecordBackend {
    func saveRecord(_ request: RecordSaveRequest, scope: CacheScope) async throws -> ConfirmedRecord
}

public enum WriteBackendFailure: Error, Equatable, Sendable {
    case conflict
    case unsupportedBase
}

public enum WriteConflict: String, Codable, Equatable, Sendable {
    case serverChanged
    case remoteDeleted
    case recordAlreadyExists
    case ambiguousCreationMissing
    case conditionalSaveRejected
    case unsupportedBase
    case unexpectedAcknowledgement
    case ambiguousGroupOutcome
    case retryLimit
}

public enum PendingState: Codable, Equatable, Sendable {
    case queued
    /// A submission may already have committed; reconcile before retrying.
    case reconciling
    case conflict(WriteConflict)
}

public struct PendingRecord: Equatable, Sendable {
    public let draft: RecordDraft
    /// Latest locally accepted revision (which may follow an in-flight head).
    public let revision: UUID
    public let state: PendingState
}

public enum LocalRecord: Equatable, Sendable {
    case confirmed(CacheLookup)
    case pending(PendingRecord)
}

/// Optimistic local comparison for a mutable SDK record exposed to callers.
/// This is a client revision witness, never a fabricated server change tag.
public enum LocalSaveExpectation: Equatable, Sendable {
    case confirmed(changeTag: String)
    case pending(revision: UUID)
    case absent
}

public struct SaveReceipt: Equatable, Sendable {
    public let id: RecordID
    public let revision: UUID
}

public struct LocalWriteStatus: Equatable, Sendable {
    public let pendingRecords: Int
    public let conflictedRecords: Int
    public let synchronizing: Bool
}

public struct LocalSyncResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable { case complete, morePending, conflicts, deferred }
    public let outcome: Outcome
    public let acknowledged: Int
    public let conflicts: Int
    public let zone: ZoneRefreshResult?
}

struct PendingMutation: Codable, Equatable {
    let revision: UUID
    let draft: RecordDraft
}

struct OutboxHead: Codable, Equatable {
    let mutation: PendingMutation
    let base: SaveBase
    var state: PendingState
    var attempts: Int
}

struct OutboxEntry: Codable, Equatable {
    var head: OutboxHead
    var tail: PendingMutation?
    var latest: PendingMutation { tail ?? head.mutation }
    var projection: PendingRecord { .init(draft: latest.draft, revision: latest.revision, state: head.state) }
    var stateCode: Int32 {
        switch head.state { case .queued: return 0; case .reconciling: return 1; case .conflict: return 2 }
    }

    func validate(in scope: CacheScope) throws {
        try head.mutation.draft.validate(in: scope)
        if let tail {
            try tail.draft.validate(in: scope)
            guard tail.revision != head.mutation.revision, tail.draft.id == head.mutation.draft.id,
                  sameBytes(tail.draft.recordType, head.mutation.draft.recordType),
                  head.state != .queued else { throw CacheError.corruptedStore }
        }
        switch head.base {
        case .existing(let snapshot):
            try snapshot.validate(in: scope)
            guard snapshot.id == head.mutation.draft.id, sameBytes(snapshot.recordType, head.mutation.draft.recordType),
                  snapshot.changeTag != nil else { throw CacheError.corruptedStore }
        case .confirmedAbsent: break
        }
        guard (0...CloudKitStash.maximumSendAttempts).contains(head.attempts),
              head.state != .queued || head.attempts == 0 else { throw CacheError.corruptedStore }
    }
}

/// Exact native atomic result; no local synthetic acknowledgement.
public typealias NativeRecordModificationResult = (
    saveResults: [CKRecord.ID: Result<CKRecord, Error>],
    deleteResults: [CKRecord.ID: Result<Void, Error>]
)

/// Native atomic transport. Durable group dispatch uses the same save-only
/// atomic operation; online-only delete/modify semantics remain unchanged.
public protocol CloudAtomicWriteBackend: CloudWriteBackend {
    func supportsAtomicWrites(scope: CacheScope) async throws -> Bool
    func validatePrepared(saving: [RecordSaveRequest], deleting: [RecordID], scope: CacheScope) throws
    func modifyRecords(saving: [RecordSaveRequest], deleting: [RecordID],
                       scope: CacheScope) async throws -> NativeRecordModificationResult
    /// Whole save-only atomic group, never decomposed into singleton saves.
    /// A committed result must contain complete, genuine confirmed snapshots.
    func commitGroup(saving: [RecordSaveRequest], scope: CacheScope) async throws -> AtomicGroupCommitResult
}

public extension CloudAtomicWriteBackend {
    // Test/custom transport may have a different metadata encoding; native
    // transport overrides with exact SDK materialization before invalidation.
    func validatePrepared(saving: [RecordSaveRequest], deleting: [RecordID], scope: CacheScope) throws {}
}

struct OnlineSaveIntent: Sendable {
    let draft: RecordDraft
    let expectation: LocalSaveExpectation
}

// Local-only durable atomic group format (SQLite v4). No CloudKit schema or
// record metadata is added. Every member is a complete immutable absolute
// draft. A dependent base is resolved only by the predecessor's exact ACK.
enum GroupSaveBase: Codable, Equatable {
    case confirmed(SaveBase)
    case after(UUID)
    case unverifiedCreation
}

struct GroupMember: Codable, Equatable {
    var mutation: PendingMutation
    var base: GroupSaveBase
    var ancestor: ConflictAncestor? = nil
    var intent: ConflictIntent? = nil

    var effectiveAncestor: ConflictAncestor {
        if let ancestor { return ancestor }
        if case .confirmed(let server) = base { return .init(server) }
        return .unknown
    }
}

struct DurableWriteGroup: Codable, Equatable {
    let id: UUID
    var members: [GroupMember]
    var state: PendingState
    var attempts: Int
    /// Optional for existing v4 envelopes. Exact immutable member revision IDs
    /// only; an unassigned top-level conflict has no fabricated per-ID cause.
    var memberFailures: [UUID: GroupMemberFailure]? = nil
    var mergeAttempts: Int? = nil
    static let maximumMergeAttempts = 3

    var stateCode: Int32 {
        switch state { case .queued: return 0; case .reconciling: return 1; case .conflict: return 2 }
    }
    var ready: Bool {
        stateCode != 2 && members.allSatisfy { if case .after = $0.base { return false }; return true }
    }
    var requiresRebase: Bool {
        members.contains { member in
            switch member.base {
            case .unverifiedCreation: return true
            case .after: return false
            case .confirmed(let base):
                guard let ancestor=member.ancestor else { return false }
                switch (ancestor,base) {
                case (.record(let draft),.existing(let snapshot)): return !draft.matches(snapshot)
                case (.absent,.confirmedAbsent): return false
                default: return true
                }
            }
        }
    }
    func validate(in scope: CacheScope) throws {
        guard (0...Self.maximumMergeAttempts).contains(mergeAttempts ?? 0), !members.isEmpty, members.count <= CloudKitStash.maximumBatch,
              (0...CloudKitStash.maximumSendAttempts).contains(attempts),
              state != .queued || attempts == 0 else { throw CacheError.corruptedStore }
        var ids = Set<RecordID>(), revisions = Set<UUID>()
        for member in members {
            let draft = member.mutation.draft
            try draft.validate(in: scope)
            guard ids.insert(draft.id).inserted, revisions.insert(member.mutation.revision).inserted else { throw CacheError.corruptedStore }
            if case .record(let ancestor)? = member.ancestor {
                try ancestor.validate(in: scope)
                guard ancestor.id == draft.id, sameBytes(ancestor.recordType,draft.recordType) else { throw CacheError.corruptedStore }
            }
            if let intent = member.intent { guard members.count > 1, intent.data.count <= 64 * 1024 else { throw CacheError.corruptedStore } }
            switch member.base {
            case .unverifiedCreation:
                guard members.count > 1, state != .reconciling, attempts == 0,
                      member.ancestor == .unknown else { throw CacheError.corruptedStore }
            case .confirmed(.existing(let snapshot)):
                try snapshot.validate(in: scope)
                guard snapshot.id == draft.id, sameBytes(snapshot.recordType,draft.recordType), snapshot.changeTag != nil else { throw CacheError.corruptedStore }
            case .confirmed(.confirmedAbsent): break
            case .after(let previous):
                guard state == .queued, attempts == 0, previous != member.mutation.revision else { throw CacheError.corruptedStore }
            }
        }
        if let failures = memberFailures {
            guard stateCode == 2, Set(failures.keys).isSubset(of:revisions) else { throw CacheError.corruptedStore }
        }
    }
}

struct GroupSaveIntent {
    let draft: RecordDraft
    let expectation: LocalSaveExpectation
    let confirmedAbsent: Bool
    var intent: ConflictIntent? = nil
    var allowUnverifiedCreation: Bool = false
}

struct GroupSaveReceipt: Equatable {
    let groupID: UUID
    let revisions: [RecordID: UUID]
}
