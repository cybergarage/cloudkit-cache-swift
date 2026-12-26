// SPDX-License-Identifier: Apache-2.0
import CloudKit

/// SDK-native async signatures for dependency injection. Native CKDatabase
/// and CloudKitCacheDatabase conform; conformance does not promise the latter
/// implements every operation (see the compatibility matrix).
public protocol CloudKitDatabaseProtocol: Sendable {
    func record(for recordID: CKRecord.ID) async throws -> CKRecord
    func records(for ids: [CKRecord.ID], desiredKeys: [CKRecord.FieldKey]?) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
    func save(_ record: CKRecord) async throws -> CKRecord
    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID], savePolicy: CKModifyRecordsOperation.RecordSavePolicy, atomically: Bool) async throws ->
        (saveResults: [CKRecord.ID: Result<CKRecord, Error>], deleteResults: [CKRecord.ID: Result<Void, Error>])
    func deleteRecord(withID recordID: CKRecord.ID) async throws -> CKRecord.ID
    func records(matching query: CKQuery, inZoneWith zoneID: CKRecordZone.ID?, desiredKeys: [CKRecord.FieldKey]?, resultsLimit: Int) async throws ->
        (matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], queryCursor: CKQueryOperation.Cursor?)
    func records(continuingMatchFrom cursor: CKQueryOperation.Cursor, desiredKeys: [CKRecord.FieldKey]?, resultsLimit: Int) async throws ->
        (matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], queryCursor: CKQueryOperation.Cursor?)
    func recordZoneChanges(inZoneWith zoneID: CKRecordZone.ID, since: CKServerChangeToken?, desiredKeys: [CKRecord.FieldKey]?, resultsLimit: Int?) async throws ->
        (modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, Error>],
         deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool)
    func recordZone(for zoneID: CKRecordZone.ID) async throws -> CKRecordZone
    func save(_ zone: CKRecordZone) async throws -> CKRecordZone
    func deleteRecordZone(withID zoneID: CKRecordZone.ID) async throws -> CKRecordZone.ID
    func subscription(for subscriptionID: CKSubscription.ID) async throws -> CKSubscription
    func save(_ subscription: CKSubscription) async throws -> CKSubscription
    func deleteSubscription(withID subscriptionID: CKSubscription.ID) async throws -> CKSubscription.ID
}
extension CKDatabase: CloudKitDatabaseProtocol {}
extension CloudKitCacheDatabase: CloudKitDatabaseProtocol {}

