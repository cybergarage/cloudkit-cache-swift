// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation

/// Optional native adapter for a caller-supplied container and one private
/// custom zone. The environment provider MUST attest the actual signed
/// CloudKit environment; CloudKit has no public environment property on
/// CKContainer or CKDatabase. Do not substitute a presumed environment.
public struct NativeCloudKitReadBackend: ZoneDeltaBackend, CloudQueryBackend, CloudFullRecordBatchBackend {
    public let zoneTokenFormat = "apple.ckrecordzone-change-token.v1"
    private let container: CKContainer
    private let zoneID: CKRecordZone.ID
    private let queryCursors = NativeQueryCursorRegistry()
    private let verifiedEnvironment: @Sendable () throws -> CloudEnvironment

    public init(container: CKContainer, zoneID: CKRecordZone.ID,
                verifiedEnvironment: @escaping @Sendable () throws -> CloudEnvironment) {
        self.container = container
        self.zoneID = zoneID
        self.verifiedEnvironment = verifiedEnvironment
    }

    public func verifiedScope() async throws -> CacheScope {
        guard let identifier = container.containerIdentifier,
              container.privateCloudDatabase.databaseScope == .private,
              try await container.accountStatus() == .available else { throw CacheError.unverifiedScope }
        let environment = try verifiedEnvironment()
        let account = try await container.userRecordID()
        guard environment == (try verifiedEnvironment()),
              try await container.accountStatus() == .available else { throw CacheError.scopeChanged }
        return try CacheScope(container: identifier, environment: environment,
                              accountRecordName: account.recordName,
                              zoneName: zoneID.zoneName, zoneOwnerName: zoneID.ownerName)
    }

    public func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        try id.validate(in: scope)
        guard let identifier = container.containerIdentifier, sameBytes(identifier, scope.container),
              sameBytes(zoneID.zoneName, scope.zoneName), sameBytes(zoneID.ownerName, scope.zoneOwnerName),
              try verifiedEnvironment() == scope.environment else { throw CacheError.scopeChanged }
        do {
            // Convenience record(for:) fetches the record without a desiredKeys
            // projection. Never interpret partialFailure or an arbitrary
            // transport failure as an authoritative deletion.
            let record = try await container.privateCloudDatabase.record(for: id.cloudKitID)
            let snapshot = try RecordSnapshot(cloudKitRecord: record, completeness: .complete)
            return .record(.init(snapshot: snapshot, completeness: .complete))
        } catch let error as CKError where error.code == .unknownItem {
            return .confirmedMissing(id)
        }
    }

    public func fetchZoneChanges(scope: CacheScope, since token: ZoneChangeToken?, limit: Int) async throws -> ZoneChangePage {
        guard (1...CloudKitStash.maximumBatch).contains(limit) else { throw CacheError.limitExceeded }
        guard let identifier = container.containerIdentifier, sameBytes(identifier, scope.container),
              sameBytes(zoneID.zoneName, scope.zoneName), sameBytes(zoneID.ownerName, scope.zoneOwnerName),
              try verifiedEnvironment() == scope.environment else { throw CacheError.scopeChanged }
        let serverToken: CKServerChangeToken?
        if let token {
            do {
                guard let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: token.data)
                else { throw CacheError.invalidToken }
                serverToken = decoded
            } catch { throw CacheError.invalidToken }
        } else { serverToken = nil }
        do {
            let page = try await container.privateCloudDatabase.recordZoneChanges(
                inZoneWith: zoneID, since: serverToken, desiredKeys: nil, resultsLimit: limit)
            guard page.modificationResultsByID.count <= limit,
                  page.deletions.count <= limit - page.modificationResultsByID.count else { throw CacheError.limitExceeded }
            var modified: [ConfirmedRecord] = []
            for (key, result) in page.modificationResultsByID {
                // A single failed record invalidates the entire page. Never
                // persist a token for a projection or silently omitted record.
                let record = try result.get().record
                let snapshot = try RecordSnapshot(cloudKitRecord: record, completeness: .complete)
                guard snapshot.id == RecordID(key) else { throw CacheError.invalidRecord }
                modified.append(.init(snapshot: snapshot, completeness: .complete))
            }
            let data = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
            return ZoneChangePage(modified: modified, deleted: page.deletions.map { RecordID($0.recordID) },
                                  nextToken: try ZoneChangeToken(data: data), moreComing: page.moreComing)
        } catch let error as CKError where error.code == .changeTokenExpired {
            throw ZoneDeltaFailure.tokenExpired
        } catch let error as CKError where error.code == .zoneNotFound {
            throw ZoneDeltaFailure.zoneUnavailable
        }
    }

    public func queryRecords(matching query: CKQuery, desiredKeys: [CKRecord.FieldKey]?,
                             resultsLimit: Int, scope: CacheScope) async throws -> NativeQueryResult {
        try validateProjection(desiredKeys)
        let limit = try boundedQueryLimit(resultsLimit)
        guard validIdentifier(query.recordType) else { throw CacheError.invalidIdentifier }
        let captured = CKQuery(recordType: query.recordType, predicate: query.predicate)
        captured.sortDescriptors = query.sortDescriptors
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        let result = try await container.privateCloudDatabase.records(
            matching: captured, inZoneWith: zoneID, desiredKeys: desiredKeys, resultsLimit: limit)
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        try validateQueryPage(result, recordType: captured.recordType, limit: limit, scope: scope)
        if let cursor = result.queryCursor {
            await queryCursors.remember(cursor, binding: .init(scope: scope, lease: nil,
                                  recordType: captured.recordType, desiredKeys: desiredKeys))
        }
        return result
    }

    public func queryRecords(continuingFrom cursor: CKQueryOperation.Cursor, desiredKeys: [CKRecord.FieldKey]?,
                             resultsLimit: Int, scope: CacheScope) async throws -> NativeQueryResult {
        try validateProjection(desiredKeys)
        let limit = try boundedQueryLimit(resultsLimit)
        let binding = try await queryCursors.require(cursor, scope: scope, desiredKeys: desiredKeys)
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        let result = try await container.privateCloudDatabase.records(
            continuingMatchFrom: cursor, desiredKeys: desiredKeys, resultsLimit: limit)
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        try validateQueryPage(result, recordType: binding.recordType, limit: limit, scope: scope)
        if let next = result.queryCursor { await queryCursors.remember(next, binding: binding) }
        return result
    }

    public func fullRecords(for ids: [RecordID], scope: CacheScope) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        guard ids.count <= CloudKitStash.maximumBatch else { throw CacheError.limitExceeded }
        var distinct = Set<RecordID>()
        for id in ids {
            try id.validate(in: scope)
            guard distinct.insert(id).inserted else { throw CacheError.duplicateIdentifier }
        }
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        let result = try await container.privateCloudDatabase.records(for: ids.map(\.cloudKitID), desiredKeys: nil)
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        try validateProjectedResults(result, ids: ids, scope: scope)
        return result
    }

    public func projectedRecords(for ids: [RecordID], desiredKeys: [CKRecord.FieldKey],
                                 scope: CacheScope) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try validateProjection(desiredKeys)
        guard ids.count <= CloudKitStash.maximumBatch else { throw CacheError.limitExceeded }
        var distinct = Set<RecordID>()
        for id in ids {
            try id.validate(in: scope)
            guard distinct.insert(id).inserted else { throw CacheError.duplicateIdentifier }
        }
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        let result = try await container.privateCloudDatabase.records(for: ids.map(\.cloudKitID), desiredKeys: desiredKeys)
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        try validateProjectedResults(result, ids: ids, scope: scope)
        return result
    }

    public func fetchRecordZone(scope: CacheScope) async throws -> CKRecordZone {
        guard try await verifiedScope() == scope else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        let result = try await container.privateCloudDatabase.recordZone(for: zoneID)
        guard try await verifiedScope() == scope,
              sameBytes(result.zoneID.zoneName, scope.zoneName), sameBytes(result.zoneID.ownerName, scope.zoneOwnerName)
        else { throw CacheError.scopeChanged }
        try Task.checkCancellation()
        return result
    }
}
