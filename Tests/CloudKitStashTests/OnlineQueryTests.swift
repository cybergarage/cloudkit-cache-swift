// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation
import XCTest
@testable import CloudKitStash

private actor QueryFixture: CloudQueryBackend, CloudWriteBackend, ZoneDeltaBackend {
    enum Failure: Error, Equatable { case offline, perRecord, unexpected }
    let zoneTokenFormat = "synthetic-query-fixture"
    var scope: CacheScope
    var rows: [RecordID: RecordSnapshot] = [:]
    var page: [(CKRecord.ID, Result<CKRecord, Error>)] = []
    var projected: [CKRecord.ID: Result<CKRecord, Error>] = [:]
    var queryCalls = 0
    var projectionCalls = 0
    var zoneCalls = 0
    var sends = 0
    var lastKeys: [CKRecord.FieldKey]?
    var lastLimit: Int?
    var lastPredicate: String?
    var lastSort: [String] = []
    var noNetwork = false
    var hold = false
    var continuation: CheckedContinuation<Void, Never>?
    init(_ scope: CacheScope) { self.scope = scope }
    func verifiedScope() async throws -> CacheScope { scope }
    func setScope(_ scope: CacheScope) { self.scope = scope }
    func seed(_ row: RecordSnapshot) { rows[row.id] = row }
    func setPage(_ page: [(CKRecord.ID, Result<CKRecord, Error>)]) { self.page = page }
    func setProjection(_ result: [CKRecord.ID: Result<CKRecord, Error>]) { projected = result }
    func offline() { noNetwork = true }
    func pause() { hold = true }
    func waiting() -> Bool { continuation != nil }
    func resume() { continuation?.resume(); continuation = nil }
    func sendCount() -> Int { sends }
    func counters() -> [Int] { [queryCalls, projectionCalls, zoneCalls] }
    func args() -> ([String]?, Int?, String?, [String]) { (lastKeys,lastLimit,lastPredicate,lastSort) }

    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        guard self.scope == scope else { throw Failure.unexpected }
        if let row = rows[id] { return .record(.init(snapshot: row, completeness: .complete)) }
        return .confirmedMissing(id)
    }
    func saveRecord(_ request: RecordSaveRequest, scope: CacheScope) async throws -> ConfirmedRecord {
        guard self.scope == scope else { throw Failure.unexpected }
        switch request.base {
        case .existing(let original):
            guard rows[original.id]?.changeTag == original.changeTag else { throw Failure.unexpected }
        case .confirmedAbsent:
            guard rows[request.draft.id] == nil else { throw Failure.unexpected }
        }
        sends += 1
        let updated = RecordSnapshot(id:request.draft.id,recordType:request.draft.recordType,
                        changeTag:"saved-\(sends)",fields:request.draft.fields)
        rows[updated.id] = updated
        return .init(snapshot:updated,completeness:.complete)
    }
    func fetchZoneChanges(scope: CacheScope, since token: ZoneChangeToken?, limit: Int) async throws -> ZoneChangePage {
        guard token == nil else { throw Failure.unexpected }
        return .init(modified: rows.values.map { .init(snapshot: $0, completeness: .complete) },
                     deleted: [], nextToken: try ZoneChangeToken(data: Data([1])), moreComing: false)
    }
    func queryRecords(matching query: CKQuery, desiredKeys: [CKRecord.FieldKey]?,
                      resultsLimit: Int, scope: CacheScope) async throws -> NativeQueryResult {
        queryCalls += 1
        lastKeys = desiredKeys; lastLimit = resultsLimit; lastPredicate = query.predicate.predicateFormat
        lastSort = query.sortDescriptors?.map { "\($0.key ?? ""):\($0.ascending)" } ?? []
        let response = page
        if hold { await withCheckedContinuation { continuation = $0 } }
        if noNetwork { throw Failure.offline }
        // Real server cursor cannot be constructed in synthetic fixtures.
        // The exact native continuation signature is compiled, while the
        // ownership registry is independently tested with opaque objects.
        return (response, nil)
    }
    func queryRecords(continuingFrom cursor: CKQueryOperation.Cursor, desiredKeys: [CKRecord.FieldKey]?,
                      resultsLimit: Int, scope: CacheScope) async throws -> NativeQueryResult {
        throw Failure.unexpected
    }
    func projectedRecords(for ids: [RecordID], desiredKeys: [CKRecord.FieldKey],
                          scope: CacheScope) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        projectionCalls += 1; lastKeys = desiredKeys
        if noNetwork { throw Failure.offline }
        return projected
    }
    func fetchRecordZone(scope: CacheScope) async throws -> CKRecordZone {
        zoneCalls += 1
        if noNetwork { throw Failure.offline }
        return CKRecordZone(zoneID: .init(zoneName: scope.zoneName, ownerName: scope.zoneOwnerName))
    }
}

@MainActor
final class OnlineQueryTests: XCTestCase {
    private func scope(_ account: String = "synthetic-query-user") throws -> CacheScope {
        try .init(container: "iCloud.example.query", environment: .development, accountRecordName: account,
                  zoneName: "ExampleZone", zoneOwnerName: "ExampleOwner")
    }
    private func row(_ name: String, _ scope: CacheScope, value: Int64 = 0) -> RecordSnapshot {
        .init(id: .init(recordName: name, zoneName: scope.zoneName, zoneOwnerName: scope.zoneOwnerName),
              recordType: "Example", changeTag: "synthetic-tag", fields: ["count": .integer(value), "other": .string("complete")])
    }
    private func native(_ row: RecordSnapshot, count: Int64? = nil) -> CKRecord {
        let record = CKRecord(recordType: row.recordType, recordID: row.id.cloudKitID)
        if let count { record["count"] = NSNumber(value: count) }
        return record
    }
    private func make(_ rows: [RecordSnapshot], scope: CacheScope, readPolicy: CloudKitReadPolicy = .cacheOnly,
                      writeMode: LocalWriteMode = .enabled) async throws ->
        (CloudKitStashDatabase, CloudKitStash, CacheSession, QueryFixture) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitStashQuerySynthetic-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let fake = QueryFixture(scope)
        for row in rows { await fake.seed(row) }
        let cache = try CloudKitStash(fileURL: directory.appendingPathComponent("store.sqlite"), backend: fake, writeMode: writeMode)
        let session = try await cache.activate(expected: scope)
        _ = try await cache.refreshZone(session: session)
        return (.init(cache: cache, session: session, readPolicy: readPolicy, writePolicy: .writeBack), cache, session, fake)
    }
    private func expect(_ expected: CacheError, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected \(expected)") }
        catch { XCTAssertEqual(error as? CacheError, expected) }
    }
    private func query() -> CKQuery {
        let q = CKQuery(recordType: "Example", predicate: NSPredicate(format: "count >= %@", NSNumber(value: 0)))
        q.sortDescriptors = [NSSortDescriptor(key: "count", ascending: false)]
        return q
    }

    func testNativeQueryPassesOptionsAndRealPerIDOrderWithoutCacheChanges() async throws {
        let s = try scope(), a = row("a",s,value:1), b = row("b",s,value:2)
        let (facade, cache, lease, fake) = try await make([a,b],scope:s)
        let db: any CloudKitDatabaseProtocol = facade
        let returned = native(b,count:99)
        await fake.setPage([(b.id.cloudKitID,.success(returned)),(a.id.cloudKitID,.failure(QueryFixture.Failure.perRecord))])
        let before = try await cache.zoneSyncStatus(session: lease)
        let q = query()
        let response = try await db.records(matching:q,inZoneWith:a.id.cloudKitID.zoneID,desiredKeys:nil,
                                            resultsLimit:CKQueryOperation.maximumResults)
        XCTAssertEqual(response.matchResults.map { RecordID($0.0) }, [b.id,a.id])
        XCTAssertTrue(try response.matchResults[0].1.get() === returned)
        XCTAssertThrowsError(try response.matchResults[1].1.get()) { XCTAssertEqual($0 as? QueryFixture.Failure,.perRecord) }
        XCTAssertNil(response.queryCursor)
        let args = await fake.args()
        XCTAssertNil(args.0); XCTAssertEqual(args.1,100); XCTAssertEqual(args.2,q.predicate.predicateFormat)
        XCTAssertEqual(args.3,["count:false"])
        let after = try await cache.zoneSyncStatus(session: lease); XCTAssertEqual(after,before)
        let cached = try await facade.record(for:b.id.cloudKitID)
        XCTAssertEqual((cached["count"] as? NSNumber)?.intValue,2)
        // Even a complete-shaped native query record is not a writable witness.
        await expect(.unverifiedWriteBase) { _ = try await facade.save(returned) }
        let pending = try await facade.syncStatus(); XCTAssertEqual(pending.pendingRecords,0)
    }

    func testQueryDoesNotOverlayOrErasePendingValue() async throws {
        let s = try scope(), a = row("a",s,value:1)
        let (db,cache,lease,fake) = try await make([a],scope:s)
        let edited = try await db.record(for:a.id.cloudKitID); edited["count"] = NSNumber(value:7)
        let accepted = try await db.save(edited)
        XCTAssertEqual((accepted["count"] as? NSNumber)?.intValue,7)
        let before = try await cache.record(id:a.id,session:lease)
        let status = try await cache.zoneSyncStatus(session:lease)
        let returned = native(a,count:1)
        await fake.setPage([(a.id.cloudKitID,.success(returned))])
        let response = try await db.records(matching: query(),inZoneWith:a.id.cloudKitID.zoneID,desiredKeys:["count"],resultsLimit:1)
        XCTAssertEqual((try response.matchResults[0].1.get()["count"] as? NSNumber)?.intValue,1)
        XCTAssertNil(try response.matchResults[0].1.get()["other"])
        let after = try await cache.record(id:a.id,session:lease)
        XCTAssertEqual(after,before)
        let afterStatus = try await cache.zoneSyncStatus(session:lease); XCTAssertEqual(afterStatus,status)
        await expect(.unverifiedWriteBase) { _ = try await db.save(returned) }
        await fake.offline()
        do { _ = try await db.records(matching:query(),inZoneWith:a.id.cloudKitID.zoneID); XCTFail("offline query cannot return cache") }
        catch { XCTAssertEqual(error as? QueryFixture.Failure,.offline) }
        let pending = try await cache.record(id:a.id,session:lease); XCTAssertEqual(pending,before)
    }

    func testProjectedBatchNilVersusEmptyAndSelectedKeys() async throws {
        let s = try scope(), a = row("a",s,value:5), b = row("b",s,value:3)
        let (db,cache,lease,fake) = try await make([a,b],scope:s)
        let original = try await cache.record(id:a.id,session:lease)
        let metadataOnly = native(a)
        await fake.setProjection([a.id.cloudKitID:.success(metadataOnly),b.id.cloudKitID:.failure(QueryFixture.Failure.perRecord)])
        let metadata = try await db.records(for:[a.id.cloudKitID,b.id.cloudKitID],desiredKeys:[])
        XCTAssertTrue(try metadata[a.id.cloudKitID]!.get() === metadataOnly)
        XCTAssertThrowsError(try metadata[b.id.cloudKitID]!.get()) { XCTAssertEqual($0 as? QueryFixture.Failure,.perRecord) }
        let empty = await fake.args(); XCTAssertEqual(empty.0,[])
        await expect(.unverifiedWriteBase) { _ = try await db.save(metadataOnly) }
        let selected = native(a,count:9)
        await fake.setProjection([a.id.cloudKitID:.success(selected)])
        let projected = try await db.records(for:[a.id.cloudKitID],desiredKeys:["count"])
        XCTAssertEqual((try projected[a.id.cloudKitID]!.get()["count"] as? NSNumber)?.intValue,9)
        let keys = await fake.args(); XCTAssertEqual(keys.0,["count"])
        let complete = try await db.records(for:[a.id.cloudKitID],desiredKeys:nil)
        XCTAssertEqual((try complete[a.id.cloudKitID]!.get()["count"] as? NSNumber)?.intValue,5)
        XCTAssertEqual(try complete[a.id.cloudKitID]!.get()["other"] as? String,"complete")
        let after = try await cache.record(id:a.id,session:lease); XCTAssertEqual(after,original)
    }

    func testRejectBroadForeignMalformedAndBoundsWithoutReplicaMutation() async throws {
        let s = try scope(), a = row("a",s), b = row("b",s)
        let (db,cache,lease,fake) = try await make([a,b],scope:s)
        let zone = a.id.cloudKitID.zoneID
        let foreign = CKRecordZone.ID(zoneName:"OtherZone",ownerName:s.zoneOwnerName)
        await expect(.notImplemented) { _ = try await db.records(matching:query()) }
        await expect(.invalidScope) { _ = try await db.records(matching:query(),inZoneWith:foreign) }
        await expect(.limitExceeded) { _ = try await db.records(matching:query(),inZoneWith:zone,resultsLimit:101) }
        await expect(.limitExceeded) { _ = try await db.records(matching:query(),inZoneWith:zone,desiredKeys:Array(repeating:"field",count:513)) }
        await expect(.duplicateIdentifier) { _ = try await db.records(for:[a.id.cloudKitID,a.id.cloudKitID],desiredKeys:[]) }
        let initial = await fake.counters(); XCTAssertEqual(initial,[0,0,0])
        let before = try await cache.record(id:a.id,session:lease)
        // Response key and record ID mismatch.
        await fake.setPage([(a.id.cloudKitID,.success(native(b)))])
        await expect(.invalidRecord) { _ = try await db.records(matching:query(),inZoneWith:zone) }
        let wrongID = CKRecord.ID(recordName:"foreign",zoneID:foreign)
        await fake.setPage([(wrongID,.failure(QueryFixture.Failure.perRecord))])
        await expect(.invalidIdentifier) { _ = try await db.records(matching:query(),inZoneWith:zone) }
        await fake.setPage([(a.id.cloudKitID,.success(native(a))),(a.id.cloudKitID,.success(native(a)))])
        await expect(.duplicateIdentifier) { _ = try await db.records(matching:query(),inZoneWith:zone) }
        await fake.setProjection([b.id.cloudKitID:.success(native(b))])
        await expect(.invalidRecord) { _ = try await db.records(for:[a.id.cloudKitID],desiredKeys:[]) }
        let after = try await cache.record(id:a.id,session:lease); XCTAssertEqual(after,before)
    }

    func testNativeZoneReadScopedAndReadOnlyBackendWorks() async throws {
        let s = try scope(), a = row("a",s)
        let (db,_,_,fake) = try await make([a],scope:s,writeMode:.disabled)
        let zoneID = a.id.cloudKitID.zoneID
        let zone = try await db.recordZone(for:zoneID); XCTAssertEqual(zone.zoneID,zoneID)
        await expect(.invalidScope) {
            _ = try await db.recordZone(for:.init(zoneName:"OtherZone",ownerName:s.zoneOwnerName))
        }
        await fake.setPage([(a.id.cloudKitID,.success(native(a)))])
        let result = try await db.records(matching:query(),inZoneWith:zoneID)
        XCTAssertEqual(result.matchResults.count,1)
        let counts = await fake.counters(); XCTAssertEqual(counts,[1,0,1])
        await expect(.notImplemented) { _ = try await db.save(zone) }
        await expect(.notImplemented) { _ = try await db.deleteRecordZone(withID:zoneID) }
    }

    func testQueryFenceAndLateAccountSwitchSuppression() async throws {
        let s = try scope(), a = row("a",s)
        let (db,cache,lease,fake) = try await make([a],scope:s)
        await fake.setPage([(a.id.cloudKitID,.success(native(a)))])
        await fake.pause()
        let task = Task { try await db.records(matching:query(),inZoneWith:a.id.cloudKitID.zoneID) }
        for _ in 0..<200 { if await fake.waiting() { break }; try await Task.sleep(for:.milliseconds(5)) }
        guard await fake.waiting() else { task.cancel(); XCTFail("no request"); return }
        await expect(.refreshInProgress) { _ = try await cache.refresh(id:a.id,session:lease) }
        await expect(.refreshInProgress) { _ = try await db.records(matching:query(),inZoneWith:a.id.cloudKitID.zoneID) }
        let other = try scope("different")
        await fake.setScope(other); let newLease = try await cache.activate(expected:other)
        await fake.resume()
        do { _ = try await task.value; XCTFail("stale account result leaked") } catch {}
        let otherCache = try await cache.record(id:a.id,session:newLease); XCTAssertEqual(otherCache,.confirmed(.miss))
    }

    func testCursorRegistryUsesObjectIdentityScopeLeaseAndProjection() throws {
        // CloudKit SDK does not provide a public cursor constructor. Test the
        // ownership logic with generic opaque objects, never fake native cursors.
        let s = try scope(), other = try scope("other"), lease = UUID()
        let registry = QueryCursorRegistry<NSObject>(), cursor = NSObject(), unrelated = NSObject()
        registry.remember(cursor,binding:.init(scope:s,lease:lease,recordType:"Example",desiredKeys:nil))
        XCTAssertEqual(try registry.require(cursor,scope:s,lease:lease,desiredKeys:nil).recordType,"Example")
        XCTAssertThrowsError(try registry.require(unrelated,scope:s,lease:lease,desiredKeys:nil))
        XCTAssertThrowsError(try registry.require(cursor,scope:other,lease:lease,desiredKeys:nil))
        XCTAssertThrowsError(try registry.require(cursor,scope:s,lease:UUID(),desiredKeys:nil))
        XCTAssertThrowsError(try registry.require(cursor,scope:s,lease:lease,desiredKeys:[]))
        registry.remember(cursor,binding:.init(scope:s,lease:lease,recordType:"Example",desiredKeys:["count","other"]))
        XCTAssertThrowsError(try registry.require(cursor,scope:s,lease:lease,desiredKeys:["other","count"]))
        XCTAssertNoThrow(try registry.require(cursor,scope:s,lease:lease,desiredKeys:["count","other"]))
        registry.removeAll()
        XCTAssertThrowsError(try registry.require(cursor,scope:s,lease:lease,desiredKeys:["count","other"]))
    }

    func testCursorRegistryBoundedAndWeak() throws {
        let s = try scope(), lease = UUID(), registry = QueryCursorRegistry<NSObject>()
        let binding = QueryCursorBinding(scope:s,lease:lease,recordType:"Example",desiredKeys:[])
        let cursors = (0..<65).map { _ in NSObject() }
        for cursor in cursors { registry.remember(cursor,binding:binding) }
        let retained = cursors.filter { (try? registry.require($0,scope:s,lease:lease,desiredKeys:[])) != nil }
        XCTAssertEqual(retained.count,64)
        weak var weakObject: NSObject?
        do { let temporary = NSObject(); weakObject = temporary; registry.remember(temporary,binding:binding) }
        XCTAssertNil(weakObject)
    }

    func testNewQueryRecordRequiresExplicitExactReadBeforeWrite() async throws {
        let s = try scope(), a = row("a",s,value:2), newlySeen = row("new",s,value:5)
        let (db,cache,lease,fake) = try await make([a],scope:s)
        await fake.seed(newlySeen)
        let result = native(newlySeen,count:5)
        result["other"] = "complete" as NSString
        await fake.setPage([(newlySeen.id.cloudKitID,.success(result))])
        let page = try await db.records(matching:query(),inZoneWith: a.id.cloudKitID.zoneID)
        XCTAssertTrue(try page.matchResults[0].1.get() === result)
        let cached = try await cache.record(id:newlySeen.id,session:lease)
        XCTAssertEqual(cached,.confirmed(.miss))
        await expect(.cacheMiss) { _ = try await db.record(for:newlySeen.id.cloudKitID) }
        await expect(.unverifiedWriteBase) { _ = try await db.save(result) }
        let exact = try await db.refreshRecord(for:newlySeen.id.cloudKitID)
        exact["count"] = NSNumber(value:6)
        _ = try await db.save(exact)
        guard case .pending = try await db.syncStatus(for:newlySeen.id.cloudKitID) else { XCTFail(); return }
    }

    func testCancellationAndOnlineFailureNeverApplyQueryResponse() async throws {
        let s = try scope(), a = row("a",s,value:2)
        let (db,cache,_,fake) = try await make([a],scope:s,readPolicy:.remoteConfirmed)
        await fake.setPage([(a.id.cloudKitID,.success(native(a,count:999)))])
        await fake.pause()
        let task = Task { try await db.records(matching:query(),inZoneWith:a.id.cloudKitID.zoneID) }
        for _ in 0..<200 { if await fake.waiting() { break }; try await Task.sleep(for:.milliseconds(5)) }
        guard await fake.waiting() else { task.cancel(); XCTFail("no request"); return }
        task.cancel(); await fake.resume()
        do { _ = try await task.value; XCTFail("cancelled query returned data") } catch {}
        let restored = try await cache.activate(expected:s)
        let cached = try await cache.record(id:a.id,session:restored)
        switch cached {
        case .confirmed(.hit(let value)), .confirmed(.stale(let value)): XCTAssertEqual(value.snapshot,a)
        default: XCTFail("cancelled online query changed replica")
        }
    }

    func testQueryDoesNotLoseAuthorizedAutomaticSaveTrigger() async throws {
        let s = try scope(), a = row("a",s,value:2)
        let (db,_,_,fake) = try await make([a],scope:s)
        await fake.setPage([(a.id.cloudKitID,.success(native(a,count:2)))])
        await fake.pause()
        let queryTask = Task { try await db.records(matching:query(),inZoneWith:a.id.cloudKitID.zoneID) }
        for _ in 0..<200 { if await fake.waiting() { break }; try await Task.sleep(for:.milliseconds(5)) }
        guard await fake.waiting() else { queryTask.cancel(); XCTFail("query not started"); return }
        // The user opts in and accepts a save while the read fence is active.
        // Both deferred triggers must be coalesced and sent once at release.
        try await db.setAutomaticSynchronization(true)
        let row = try await db.record(for:a.id.cloudKitID)
        row["count"] = NSNumber(value:8)
        _ = try await db.save(row)
        let before = await fake.sendCount(); XCTAssertEqual(before,0)
        await fake.resume()
        _ = try await queryTask.value
        for _ in 0..<200 {
            let status = try await db.syncStatus()
            if status.pendingRecords == 0 { break }
            try await Task.sleep(for:.milliseconds(5))
        }
        let status = try await db.syncStatus(), sent = await fake.sendCount()
        XCTAssertEqual(status.pendingRecords,0); XCTAssertEqual(sent,1)
        // Stop the opted-in automatic worker before the test fixture removes SQLite.
        await db.deactivate()
    }
}
