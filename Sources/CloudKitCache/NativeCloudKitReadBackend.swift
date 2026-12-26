// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation

/// Optional native adapter for a caller-supplied container and one private
/// custom zone. The environment provider MUST attest the actual signed
/// CloudKit environment; CloudKit has no public environment property on
/// CKContainer or CKDatabase. Do not substitute a presumed environment.
public struct NativeCloudKitReadBackend: ZoneDeltaBackend {
    public let zoneTokenFormat = "apple.ckrecordzone-change-token.v1"
    private let container: CKContainer
    private let zoneID: CKRecordZone.ID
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
        guard (1...CloudKitCache.maximumBatch).contains(limit) else { throw CacheError.limitExceeded }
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

}
