// SPDX-License-Identifier: Apache-2.0
import CloudKit

/// Optional native adapter for a caller-supplied container and one private
/// custom zone. The environment provider MUST attest the actual signed
/// CloudKit environment; CloudKit has no public environment property on
/// CKContainer or CKDatabase. Do not substitute a presumed environment.
public struct NativeCloudKitReadBackend: CloudRecordBackend {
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
}
