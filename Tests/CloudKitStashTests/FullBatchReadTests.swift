// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation
import XCTest
@testable import CloudKitStash

private actor BatchFixture: CloudFullRecordBatchBackend, CloudWriteBackend, ZoneDeltaBackend {
    enum Failure: Error, Equatable { case offline, perRecord }
    let zoneTokenFormat = "synthetic-full-batch"
    var scope: CacheScope
    var responses: [CKRecord.ID: Result<CKRecord, Error>] = [:]
    var calls: [[RecordID]] = []
    var singleRows: [RecordID:RecordSnapshot] = [:]
    var singles = 0, saves = 0
    var pause = false, malformed = false, offline = false
    var held: [String: CheckedContinuation<Void, Never>] = [:]
    init(_ scope: CacheScope) { self.scope = scope }
    func verifiedScope() async throws -> CacheScope { scope }
    func setScope(_ scope: CacheScope) { self.scope = scope }
    func setResponse(_ response: [CKRecord.ID: Result<CKRecord, Error>]) { responses = response }
    func setPause(_ value: Bool) { pause = value }
    func seedSingle(_ row: RecordSnapshot) { singleRows[row.id] = row }
    func setMalformed(_ value: Bool) { malformed = value }
    func setOffline(_ value: Bool) { offline = value }
    func waitingCount() -> Int { held.count }
    func resume(_ name: String) { held.removeValue(forKey: name)?.resume() }
    func resumeAll() { let values = held.values; held.removeAll(); for value in values { value.resume() } }
    func counters() -> (Int,Int,Int) { (calls.count,singles,saves) }
    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        singles += 1; if let row=singleRows[id] {return .record(.init(snapshot:row,completeness:.complete))};throw Failure.offline
    }
    func fullRecords(for ids: [RecordID], scope: CacheScope) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        calls.append(ids)
        let result = malformed ? responses : responses.filter { Set(ids).contains(RecordID($0.key)) }
        if pause { await withCheckedContinuation { held[ids[0].recordName] = $0 } }
        if offline { throw Failure.offline }
        return result
    }
    func saveRecord(_ request: RecordSaveRequest, scope: CacheScope) async throws -> ConfirmedRecord {
        guard case .existing(let base)=request.base,singleRows[request.draft.id]?.changeTag==base.changeTag else {throw Failure.offline}
        saves += 1
        let row=RecordSnapshot(id:request.draft.id,recordType:request.draft.recordType,changeTag:"updated-\(saves)",fields:request.draft.fields)
        singleRows[row.id]=row;return .init(snapshot:row,completeness:.complete)
    }
    func fetchZoneChanges(scope: CacheScope, since token: ZoneChangeToken?, limit: Int) async throws -> ZoneChangePage {
        .init(modified: [], deleted: [], nextToken: try ZoneChangeToken(data: Data([1])), moreComing: false)
    }
}

@MainActor final class FullBatchReadTests: XCTestCase {
    private func scope(_ account: String = "synthetic-batch-user") throws -> CacheScope {
        try .init(container:"iCloud.example.batch",environment:.development,accountRecordName:account,
                  zoneName:"ExampleZone",zoneOwnerName:"ExampleOwner")
    }
    private func id(_ name: String, _ scope: CacheScope) -> RecordID {
        .init(recordName:name,zoneName:scope.zoneName,zoneOwnerName:scope.zoneOwnerName)
    }
    private func snapshot(_ id: RecordID, _ value: Int64) -> RecordSnapshot {
        .init(id:id,recordType:"Example",changeTag:"synthetic-base",fields:["count":.integer(value)])
    }
    private func native(_ id: RecordID, _ value: Int64) -> CKRecord {
        let r=CKRecord(recordType:"Example",recordID:id.cloudKitID);r["count"]=NSNumber(value:value);return r
    }
    private func make(_ scope: CacheScope, readPolicy: CloudKitReadPolicy = .remoteConfirmed) async throws ->
        (CloudKitStashDatabase,CloudKitStash,CacheSession,BatchFixture) {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitStashFullBatchSynthetic-\(UUID())")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        addTeardownBlock { try FileManager.default.removeItem(at:dir) }
        let fake=BatchFixture(scope), cache=try CloudKitStash(fileURL:dir.appendingPathComponent("store.sqlite"),backend:fake,writeMode:.enabled)
        let session=try await cache.activate(expected:scope)
        return (.init(cache:cache,session:session,readPolicy:readPolicy,writePolicy:.writeBack),cache,session,fake)
    }
    // XCTest async assertions must evaluate actor values outside autoclosures.
    private func confirmed(_ cache:CloudKitStash,_ session:CacheSession,_ id:RecordID) async throws -> RecordSnapshot? {
        switch try await cache.cachedRecord(id:id,session:session) {
        case .hit(let r),.stale(let r):return r.snapshot
        case .miss:return nil
        }
    }
    private func seed(_ cache:CloudKitStash,_ session:CacheSession,_ rows:[RecordSnapshot]) async throws {
        try await cache.applyCommittedChanges(saved:rows.map{.init(snapshot:$0,completeness:.complete)},deleted:[],session:session)
    }
    private func waitFor(_ fake:BatchFixture,_ n:Int) async throws {
        for _ in 0..<200 {if await fake.waitingCount()==n{return};try await Task.sleep(for:.milliseconds(5))}
        await fake.resumeAll();throw CacheError.refreshInProgress
    }

    func testOneNativeFullBatchPreservesPerIDResultsAndPendingOverlay() async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),c=id("c",s),d=id("d",s)
        let (db,cache,session,fake)=try await make(s)
        try await seed(cache,session,[snapshot(a,1),snapshot(b,2),snapshot(c,3),snapshot(d,4)])
        let local=try await cache.save(.init(snapshot:snapshot(a,10)),completeness:.complete,expectation:.confirmed(changeTag:"synthetic-base"),session:session)
        let responseA=native(a,11), unsupported=native(d,44)
        unsupported["reference"] = CKRecord.Reference(recordID:a.cloudKitID,action:.none)
        let missing=CKError(.unknownItem), perRecord=BatchFixture.Failure.perRecord
        await fake.setResponse([a.cloudKitID:.success(responseA),b.cloudKitID:.failure(missing),c.cloudKitID:.failure(perRecord),d.cloudKitID:.success(unsupported)])
        let result=try await db.records(for:[a,b,c,d].map(\.cloudKitID),desiredKeys:nil)
        XCTAssertTrue(try result[a.cloudKitID]?.get() === responseA)
        XCTAssertTrue(try result[d.cloudKitID]?.get() === unsupported)
        XCTAssertThrowsError(try result[b.cloudKitID]?.get()){XCTAssertEqual(($0 as? CKError)?.code,.unknownItem)}
        XCTAssertThrowsError(try result[c.cloudKitID]?.get()){XCTAssertEqual($0 as? BatchFixture.Failure,.perRecord)}
        let counters=await fake.counters();XCTAssertEqual(counters.0,1);XCTAssertEqual(counters.1,0)
        let av=try await confirmed(cache,session,a),bv=try await confirmed(cache,session,b),cv=try await confirmed(cache,session,c),dv=try await confirmed(cache,session,d)
        XCTAssertEqual(av?.fields["count"],.integer(11));XCTAssertNil(bv);XCTAssertEqual(cv?.fields["count"],.integer(3));XCTAssertNil(dv)
        guard case .stale=try await cache.cachedRecord(id:c,session:session) else {XCTFail("non-not-found error erased or marked row fresh");return}
        guard case .pending(let pending)=try await cache.record(id:a,session:session) else {XCTFail("lost outbox");return}
        XCTAssertEqual(pending.revision,local.revision);XCTAssertEqual(pending.draft.fields["count"],.integer(10))
        // Native unsupported/full unversioned fixtures cannot become CAS witnesses.
        do{_=try await db.save(unsupported);XCTFail("unsupported native success writable")}catch{XCTAssertEqual(error as? CacheError,.unverifiedWriteBase)}
        // Exact missing permits a create; unsupported result does not.
        _=try await cache.save(.init(snapshot:snapshot(b,20)),completeness:.complete,expectation:.absent,session:session)
        do{_=try await cache.save(.init(snapshot:snapshot(d,40)),completeness:.complete,expectation:.absent,session:session);XCTFail("unsupported became absence")}
        catch{XCTAssertEqual(error as? CacheError,.unverifiedWriteBase)}
        await db.deactivate()
    }

    func testMalformedAndOversizedBatchDoesNotPublishPartially() async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),foreign=id("foreign",s)
        let (db,cache,session,fake)=try await make(s)
        try await seed(cache,session,[snapshot(a,1),snapshot(b,2)])
        await fake.setResponse([a.cloudKitID:.success(native(a,10)),foreign.cloudKitID:.success(native(foreign,50))]);await fake.setMalformed(true)
        do{_=try await db.records(for:[a,b].map(\.cloudKitID));XCTFail("foreign/missing ID accepted")}catch{XCTAssertEqual(error as? CacheError,.invalidRecord)}
        let original=try await confirmed(cache,session,a);XCTAssertEqual(original?.fields["count"],.integer(1))
        let big=native(b,22);big["payload"]=Data(repeating:0,count:1_048_576) as NSData
        await fake.setMalformed(false);await fake.setResponse([a.cloudKitID:.success(native(a,11)),b.cloudKitID:.success(big)])
        do{_=try await db.records(for:[a,b].map(\.cloudKitID));XCTFail("oversized batch accepted")}catch{XCTAssertEqual(error as? CacheError,.limitExceeded)}
        let av=try await confirmed(cache,session,a),bv=try await confirmed(cache,session,b);XCTAssertEqual(av?.fields["count"],.integer(1));XCTAssertEqual(bv?.fields["count"],.integer(2))
        await db.deactivate()
    }

    func testFourDisjointReadsRejectOverlapAndExclusiveOperations() async throws {
        let s=try scope(),ids=(0..<5).map{id("r\($0)",s)}
        let (db,cache,session,fake)=try await make(s)
        await fake.setResponse(Dictionary(uniqueKeysWithValues:ids.map{($0.cloudKitID,.success(native($0,7)))}));await fake.setPause(true)
        var tasks:[Task<[CKRecord.ID:Result<CKRecord,Error>],Error>]=[]
        for n in 0..<4 {tasks.append(Task{try await db.records(for:[ids[n].cloudKitID])});try await waitFor(fake,n+1)}
        do{_=try await db.records(for:[ids[0].cloudKitID]);XCTFail("overlap accepted")}catch{XCTAssertEqual(error as? CacheError,.refreshInProgress)}
        do{_=try await db.records(for:[ids[4].cloudKitID]);XCTFail("fifth accepted")}catch{XCTAssertEqual(error as? CacheError,.refreshInProgress)}
        do{_=try await cache.refreshZone(session:session);XCTFail("zone refresh accepted during exact reads")}catch{XCTAssertEqual(error as? CacheError,.refreshInProgress)}
        do{_=try await cache.synchronize(session:session);XCTFail("sync overlapping")}catch{XCTAssertEqual(error as? CacheError,.refreshInProgress)}
        do{try await cache.applyCommittedChanges(saved:[],deleted:[ids[0]],session:session);XCTFail("apply overlapping")}catch{XCTAssertEqual(error as? CacheError,.refreshInProgress)}
        for n in (0..<4).reversed(){await fake.resume(ids[n].recordName);_=try await tasks[n].value}
        let calls=await fake.counters();XCTAssertEqual(calls.0,4);XCTAssertEqual(calls.1,0)
        for n in 0..<4 {let row=try await confirmed(cache,session,ids[n]);XCTAssertEqual(row?.fields["count"],.integer(7))}
        await fake.setPause(false);_=try await db.records(for:[ids[4].cloudKitID])
        await db.deactivate()
    }

    func testLateBatchCannotPublishAfterIdentitySwitchOrInvalidation() async throws {
        let s=try scope(),a=id("a",s),b=id("b",s)
        let (db,cache,session,fake)=try await make(s)
        try await seed(cache,session,[snapshot(a,1),snapshot(b,2)])
        await fake.setResponse([a.cloudKitID:.success(native(a,99)),b.cloudKitID:.success(native(b,88))]);await fake.setPause(true)
        let first=Task{try await db.records(for:[a.cloudKitID])};try await waitFor(fake,1)
        let second=Task{try await db.records(for:[b.cloudKitID])};try await waitFor(fake,2)
        await fake.setScope(try scope("other-synthetic-account"));await fake.resumeAll()
        for task in [first,second] {do{_=try await task.value;XCTFail("old account leaked")}catch{}}
        await fake.setScope(s);let valid=try await cache.activate(expected:s)
        let av=try await confirmed(cache,valid,a),bv=try await confirmed(cache,valid,b);XCTAssertEqual(av?.fields["count"],.integer(1));XCTAssertEqual(bv?.fields["count"],.integer(2))
        let third=Task{try await cache.fullRecords(for:[a],session:valid)};try await waitFor(fake,1)
        try await cache.invalidate(session:valid);await fake.resumeAll()
        do{_=try await third.value;XCTFail("late invalidated batch repopulated")}catch{}
        let fresh=try await cache.activate(expected:s);let row=try await confirmed(cache,fresh,a);XCTAssertNil(row)
        await cache.deactivate()
    }

    func testCacheOnlyNilBatchDoesNotCallNativeAndValidatesBeforeNetwork() async throws {
        let s=try scope(),a=id("a",s),b=id("b",s)
        let (db,cache,session,fake)=try await make(s,readPolicy:.cacheOnly)
        try await seed(cache,session,[snapshot(a,1)])
        let result=try await db.records(for:[a,b].map(\.cloudKitID))
        XCTAssertEqual((try result[a.cloudKitID]?.get()["count"] as? NSNumber)?.int64Value,1)
        XCTAssertThrowsError(try result[b.cloudKitID]?.get()){XCTAssertEqual($0 as? CacheError,.cacheMiss)}
        let remote=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.remoteConfirmed,writePolicy:.writeBack)
        do{_=try await remote.records(for:[a.cloudKitID,a.cloudKitID]);XCTFail("duplicate accepted")}catch{XCTAssertEqual(error as? CacheError,.duplicateIdentifier)}
        let foreign=id("a",try .init(container:s.container,environment:s.environment,accountRecordName:s.accountRecordName,zoneName:"OtherZone",zoneOwnerName:s.zoneOwnerName))
        do{_=try await remote.records(for:[foreign.cloudKitID]);XCTFail("foreign accepted")}catch{XCTAssertEqual(error as? CacheError,.invalidIdentifier)}
        let counters=await fake.counters();XCTAssertEqual(counters.0,0);XCTAssertEqual(counters.1,0)
        await db.deactivate()
    }
    func testOptedInSyncTriggerWaitsForLastExactRead() async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),c=id("c",s)
        let (db,cache,session,fake)=try await make(s)
        try await seed(cache,session,[snapshot(c,1)]);await fake.seedSingle(snapshot(c,1))
        await fake.setResponse([a.cloudKitID:.success(native(a,11)),b.cloudKitID:.success(native(b,22))]);await fake.setPause(true)
        let first=Task{try await db.records(for:[a.cloudKitID])};try await waitFor(fake,1)
        let second=Task{try await db.records(for:[b.cloudKitID])};try await waitFor(fake,2)
        try await db.setAutomaticSynchronization(true)
        _=try await cache.save(.init(snapshot:snapshot(c,2)),completeness:.complete,expectation:.confirmed(changeTag:"synthetic-base"),session:session)
        await fake.resume("a");_=try await first.value
        let before=await fake.counters();XCTAssertEqual(before.2,0)
        await fake.resume("b");_=try await second.value
        for _ in 0..<200 {if try await db.syncStatus().pendingRecords==0{break};try await Task.sleep(for:.milliseconds(5))}
        let status=try await db.syncStatus(), after=await fake.counters();XCTAssertEqual(status.pendingRecords,0);XCTAssertEqual(after.2,1)
        await db.deactivate()
    }

}
