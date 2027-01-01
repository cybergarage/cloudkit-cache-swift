// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation

/// Explicitly chosen by write-capable callers. The read-only native adapter
/// remains mutation-free; the cache separately requires .enabled write mode.
public struct NativeCloudKitWriteBackend: ZoneDeltaBackend, CloudAtomicWriteBackend, CloudQueryBackend, CloudFullRecordBatchBackend {
    private let read: NativeCloudKitReadBackend
    private let container: CKContainer
    public var zoneTokenFormat: String { read.zoneTokenFormat }

    public init(container: CKContainer, zoneID: CKRecordZone.ID,
                verifiedEnvironment: @escaping @Sendable () throws -> CloudEnvironment) {
        self.container = container
        self.read = .init(container: container, zoneID: zoneID, verifiedEnvironment: verifiedEnvironment)
    }
    public func verifiedScope() async throws -> CacheScope { try await read.verifiedScope() }
    public func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        try await read.fetchRecord(id: id, scope: scope)
    }
    public func fetchZoneChanges(scope: CacheScope, since token: ZoneChangeToken?, limit: Int) async throws -> ZoneChangePage {
        try await read.fetchZoneChanges(scope: scope, since: token, limit: limit)
    }

    public func queryRecords(matching query: CKQuery, desiredKeys: [CKRecord.FieldKey]?,
                             resultsLimit: Int, scope: CacheScope) async throws -> NativeQueryResult {
        try await read.queryRecords(matching: query, desiredKeys: desiredKeys, resultsLimit: resultsLimit, scope: scope)
    }
    public func queryRecords(continuingFrom cursor: CKQueryOperation.Cursor, desiredKeys: [CKRecord.FieldKey]?,
                             resultsLimit: Int, scope: CacheScope) async throws -> NativeQueryResult {
        try await read.queryRecords(continuingFrom: cursor, desiredKeys: desiredKeys, resultsLimit: resultsLimit, scope: scope)
    }
    public func fullRecords(for ids: [RecordID], scope: CacheScope) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try await read.fullRecords(for: ids, scope: scope)
    }
    public func projectedRecords(for ids: [RecordID], desiredKeys: [CKRecord.FieldKey],
                                 scope: CacheScope) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try await read.projectedRecords(for: ids, desiredKeys: desiredKeys, scope: scope)
    }
    public func fetchRecordZone(scope: CacheScope) async throws -> CKRecordZone {
        try await read.fetchRecordZone(scope: scope)
    }

    /// Build one conditional record using only the complete original system
    /// metadata and exact complete absolute user fields. Internal so synthetic
    /// tests may verify materialization without connecting to CloudKit.
    static func materialize(_ request: RecordSaveRequest, scope: CacheScope) throws -> CKRecord {
        let draft = request.draft
        try draft.validate(in: scope)
        let record: CKRecord
        switch request.base {
        case .confirmedAbsent:
            record = CKRecord(recordType: draft.recordType, recordID: draft.id.cloudKitID)
        case .existing(let original):
            try original.validate(in: scope)
            guard original.id == draft.id, sameBytes(original.recordType, draft.recordType),
                  let changeTag = original.changeTag, let metadata = original.systemFields else {
                throw WriteBackendFailure.unsupportedBase
            }
            do {
                let unarchiver = try NSKeyedUnarchiver(forReadingFrom: metadata)
                unarchiver.requiresSecureCoding = true
                defer { unarchiver.finishDecoding() }
                guard let restored = CKRecord(coder: unarchiver), !(restored is CKShare),
                      RecordID(restored.recordID) == draft.id, sameBytes(restored.recordType, draft.recordType),
                      let restoredTag = restored.recordChangeTag, sameBytes(restoredTag, changeTag) else {
                    throw WriteBackendFailure.unsupportedBase
                }
                record = restored
            } catch { throw WriteBackendFailure.unsupportedBase }
            // Restore the original complete user fields before explicitly
            // clearing keys absent from the desired absolute value.
            assign(original.fields, to: record)
            for key in original.fields.keys where !draft.fields.keys.contains(where: { sameBytes($0, key) }) {
                record[key] = nil
            }
        }
        assign(draft.fields, to: record)
        return record
    }

    private static func assign(_ fields: [String: RecordValue], to record: CKRecord) {
        for (key, value) in fields {
            switch value {
            case .string(let v): record[key] = v as NSString
            case .integer(let v): record[key] = NSNumber(value: v)
            case .double(let v): record[key] = NSNumber(value: v)
            case .boolean(let v): record[key] = NSNumber(value: v)
            case .date(let v): record[key] = v as NSDate
            case .data(let v): record[key] = v as NSData
            }
        }
    }

    public func saveRecord(_ request: RecordSaveRequest, scope: CacheScope) async throws -> ConfirmedRecord {
        // Re-attest identity immediately before asking CloudKit to save.
        // The coordinator also checks scope before dispatch and after response.
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        let record = try Self.materialize(request, scope: scope)
        do {
            let result = try await container.privateCloudDatabase.modifyRecords(
                saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
            guard result.saveResults.count == 1, result.deleteResults.isEmpty,
                  let saved = result.saveResults[record.recordID] else { throw CacheError.invalidRecord }
            let snapshot = try RecordSnapshot(cloudKitRecord: saved.get(), completeness: .complete)
            return .init(snapshot: snapshot, completeness: .complete)
        } catch let error as CKError where error.code == .serverRecordChanged || error.code == .unknownItem {
            throw WriteBackendFailure.conflict
        }
    }

    public func supportsAtomicWrites(scope: CacheScope) async throws -> Bool {
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        let zone = try await container.privateCloudDatabase.recordZone(for: .init(zoneName: scope.zoneName, ownerName: scope.zoneOwnerName))
        guard sameBytes(zone.zoneID.zoneName, scope.zoneName), sameBytes(zone.zoneID.ownerName, scope.zoneOwnerName),
              try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        return zone.capabilities.contains(.atomic)
    }

    public func validatePrepared(saving: [RecordSaveRequest], deleting: [RecordID], scope: CacheScope) throws {
        for request in saving { _ = try Self.materialize(request, scope: scope) }
        for id in deleting { try id.validate(in: scope) }
    }

    public func modifyRecords(saving: [RecordSaveRequest], deleting: [RecordID],
                              scope: CacheScope) async throws -> NativeRecordModificationResult {
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        let records = try saving.map { try Self.materialize($0, scope: scope) }
        for id in deleting { try id.validate(in: scope) }
        try Task.checkCancellation()
        // Single native request. Return the real SDK result and native errors.
        return try await container.privateCloudDatabase.modifyRecords(
            saving: records, deleting: deleting.map(\.cloudKitID),
            savePolicy: .ifServerRecordUnchanged, atomically: true)
    }
}
