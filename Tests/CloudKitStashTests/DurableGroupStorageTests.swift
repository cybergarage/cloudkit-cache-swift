// SPDX-License-Identifier: Apache-2.0
import CSQLite
import Darwin
import Foundation
import XCTest
@testable import CloudKitStash

/// Entirely local fixture. No CloudKit backend or network in this suite.
final class DurableGroupStorageTests: XCTestCase {
    private func scope(_ account:String = "fixture-account") throws -> CacheScope {
        try .init(container:"iCloud.example.group",environment:.development,accountRecordName:account,zoneName:"FixtureZone",zoneOwnerName:"FixtureOwner")
    }
    private func id(_ name:String,_ s:CacheScope)->RecordID { .init(recordName:name,zoneName:s.zoneName,zoneOwnerName:s.zoneOwnerName) }
    private func row(_ id:RecordID,_ value:Int64,tag:String="base")->RecordSnapshot {
        .init(id:id,recordType:"Example",changeTag:tag,fields:["value":.integer(value)])
    }
    private func intent(_ row:RecordSnapshot,_ expectation:LocalSaveExpectation,absent:Bool=false)->GroupSaveIntent {
        .init(draft:.init(snapshot:row),expectation:expectation,confirmedAbsent:absent)
    }
    private func path() throws -> URL {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitStashGroupSynthetic-\(UUID())")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        addTeardownBlock {try FileManager.default.removeItem(at:dir)}
        return dir.appendingPathComponent("cache.sqlite")
    }
    private func sql(_ url:URL,_ work:(OpaquePointer)throws->Void) throws {
        var db:OpaquePointer?;guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READWRITE,nil)==SQLITE_OK,let db else {throw CacheError.databaseFailure(SQLITE_CANTOPEN)}
        defer{sqlite3_close(db)};try work(db)
    }
    private func exec(_ url:URL,_ command:String) throws {try sql(url){db in guard sqlite3_exec(db,command,nil,nil,nil)==SQLITE_OK else{throw CacheError.databaseFailure(sqlite3_errcode(db))}}}
    private func scalar(_ url:URL,_ command:String) throws -> Int64 {
        var result:Int64=0;try sql(url){db in var stmt:OpaquePointer?;guard sqlite3_prepare_v2(db,command,-1,&stmt,nil)==SQLITE_OK,let stmt else{throw CacheError.databaseFailure(sqlite3_errcode(db))};defer{sqlite3_finalize(stmt)};guard sqlite3_step(stmt)==SQLITE_ROW else{throw CacheError.corruptedStore};result=sqlite3_column_int64(stmt,0)};return result
    }
    private func rev(_ receipt:GroupSaveReceipt,_ id:RecordID)throws->UUID {try XCTUnwrap(receipt.revisions[id])}

    func testOverlappingGroupsDurableProjectionAndExactWholeAcknowledgement() throws {
        let s=try scope(),p=id("fence",s),a=id("item-a",s),b=id("item-b",s),url=try path()
        var store:SQLiteStore?=try SQLiteStore(url:url)
        let initial=row(p,0)
        try store!.apply(scope:s,saved:[initial],deleted:[],verifiedAt:.now)
        let first=try store!.enqueueGroup(scope:s,intents:[intent(initial,.confirmed(changeTag:"base")),intent(row(a,1),.absent,absent:true)])
        let second=try store!.enqueueGroup(scope:s,intents:[intent(initial,.pending(revision:try rev(first,p))),intent(row(b,2),.absent,absent:true)])
        XCTAssertEqual(try store!.pendingCounts(scope:s).count,3)
        XCTAssertEqual(try store!.pendingProjection(scope:s,id:p)?.revision,try rev(second,p))
        XCTAssertNil(try store!.nextPending(scope:s),"legacy singleton worker must never split groups")
        XCTAssertThrowsError(try store!.markGroupAttempt(scope:s,groupID:second.groupID))
        let requests=try store!.markGroupAttempt(scope:s,groupID:first.groupID)
        XCTAssertEqual(requests.count,2);XCTAssertEqual(requests.first(where:{$0.draft.id==p})?.base,.existing(initial))
        XCTAssertEqual(try store!.pendingProjection(scope:s,id:b)?.state,.reconciling)
        store=nil;store=try SQLiteStore(url:url)
        XCTAssertEqual(try store!.pendingProjection(scope:s,id:a)?.state,.reconciling)
        XCTAssertEqual(try store!.pendingProjection(scope:s,id:p)?.revision,try rev(second,p))
        XCTAssertThrowsError(try store!.acknowledgeGroup(scope:s,groupID:first.groupID,snapshots:[row(p,0,tag:"a-tag")],now:.now))
        XCTAssertThrowsError(try store!.acknowledgeGroup(scope:s,groupID:first.groupID,snapshots:[row(p,0),row(a,1,tag:"a-item")],now:.now),"unchanged fence tag cannot acknowledge")
        XCTAssertEqual(try store!.record(scope:s,id:p)?.snapshot,initial)
        XCTAssertNil(try store!.record(scope:s,id:a))
        try store!.acknowledgeGroup(scope:s,groupID:first.groupID,snapshots:[row(p,0,tag:"a-tag"),row(a,1,tag:"a-item")],now:.now)
        XCTAssertNil(try store!.pendingProjection(scope:s,id:a));XCTAssertEqual(try store!.pendingProjection(scope:s,id:b)?.state,.queued)
        let follow=try store!.markGroupAttempt(scope:s,groupID:second.groupID)
        XCTAssertEqual(follow.first(where:{$0.draft.id==p})?.base,.existing(row(p,0,tag:"a-tag")))
        XCTAssertEqual(follow.first(where:{$0.draft.id==b})?.base,.confirmedAbsent)
        try store!.acknowledgeGroup(scope:s,groupID:second.groupID,snapshots:[row(p,0,tag:"b-tag"),row(b,2,tag:"b-item")],now:.now)
        XCTAssertEqual(try store!.pendingCounts(scope:s).count,0)
        XCTAssertEqual(try store!.record(scope:s,id:b)?.snapshot.fields["value"],.integer(2))
    }

    func testGroupAdmissionRejectsStaleDuplicateAndPartialSQLiteCommit() throws {
        let s=try scope(),p=id("fence",s),a=id("item-a",s),url=try path(),store=try SQLiteStore(url:url)
        let initial=row(p,0);try store.apply(scope:s,saved:[initial],deleted:[],verifiedAt:.now)
        XCTAssertThrowsError(try store.enqueueGroup(scope:s,intents:[intent(initial,.confirmed(changeTag:"wrong")),intent(row(a,1),.absent,absent:true)]))
        XCTAssertThrowsError(try store.enqueueGroup(scope:s,intents:[intent(initial,.confirmed(changeTag:"base")),intent(initial,.confirmed(changeTag:"base"))]))
        try exec(url,"CREATE TRIGGER synthetic_member_failure BEFORE INSERT ON pending_members WHEN NEW.record_name='item-a' BEGIN SELECT RAISE(ABORT,'synthetic'); END;")
        XCTAssertThrowsError(try store.enqueueGroup(scope:s,intents:[intent(initial,.confirmed(changeTag:"base")),intent(row(a,1),.absent,absent:true)]))
        XCTAssertEqual(try scalar(url,"SELECT count(*) FROM pending_groups"),0);XCTAssertEqual(try scalar(url,"SELECT count(*) FROM pending_members"),0)
        XCTAssertEqual(try store.pendingCounts(scope:s).count,0);XCTAssertEqual(try store.record(scope:s,id:p)?.snapshot,initial)
        try exec(url,"DROP TRIGGER synthetic_member_failure;")
        _=try store.enqueueGroup(scope:s,intents:[intent(initial,.confirmed(changeTag:"base")),intent(row(a,1),.absent,absent:true)])
        XCTAssertEqual(try store.pendingCounts(scope:s).count,2)
    }

    func testConflictBlocksDependentWholeGroupAndDiscardDoesNotSplit() throws {
        let s=try scope(),p=id("fence",s),a=id("a",s),b=id("b",s),c=id("independent",s),url=try path(),store=try SQLiteStore(url:url)
        let base=row(p,0),independent=row(c,5);try store.apply(scope:s,saved:[base,independent],deleted:[],verifiedAt:.now)
        let first=try store.enqueueGroup(scope:s,intents:[intent(base,.confirmed(changeTag:"base")),intent(row(a,1),.absent,absent:true)])
        let second=try store.enqueueGroup(scope:s,intents:[intent(base,.pending(revision:try rev(first,p))),intent(row(b,2),.absent,absent:true)])
        _=try store.markGroupAttempt(scope:s,groupID:first.groupID)
        try store.markGroupConflict(scope:s,groupID:first.groupID,reason:.conditionalSaveRejected)
        XCTAssertEqual(try store.pendingProjection(scope:s,id:b)?.state,.conflict(.conditionalSaveRejected))
        XCTAssertThrowsError(try store.markGroupAttempt(scope:s,groupID:second.groupID))
        XCTAssertThrowsError(try store.discardPending(scope:s,id:p,expectedLatest:try rev(second,p)))
        _=try store.enqueue(scope:s,draft:.init(snapshot:row(c,6)),confirmedAbsent:false,expectation:.confirmed(changeTag:"base"))
        XCTAssertEqual(try store.nextPending(scope:s)?.head.mutation.draft.id,c)
        XCTAssertEqual(try store.pendingCounts(scope:s).conflicts,3)
        try store.invalidate(scope:s)
        XCTAssertEqual(try store.pendingCounts(scope:s).count,4)
        XCTAssertEqual(try store.effectiveIDs(scope:s,type:"Example",after:nil,limit:100).map(\.recordName),["a","b","fence","independent"])
        XCTAssertEqual(try store.pendingCounts(scope:scope("other-account")).count,0)
    }

    func testUnknownCreationAndOpaqueIntentPersistUntilExactRebase() throws {
        let s=try scope(),a=id("a",s),b=id("b",s),url=try path()
        var store:SQLiteStore?=try SQLiteStore(url:url)
        let opaque=ConflictIntent(data:Data("opaque".utf8))
        let first=try store!.enqueueGroup(scope:s,intents:[
            .init(draft:.init(snapshot:row(a,1)),expectation:.absent,confirmedAbsent:false,intent:opaque,allowUnverifiedCreation:true),
            intent(row(b,2),.absent,absent:true)])
        store=nil;store=try SQLiteStore(url:url)
        let pending=try XCTUnwrap(store!.nextReadyGroup(scope:s))
        XCTAssertTrue(pending.requiresRebase)
        XCTAssertEqual(pending.members[0].effectiveAncestor,.unknown)
        XCTAssertEqual(pending.members[0].intent,opaque)
        XCTAssertThrowsError(try store!.markGroupAttempt(scope:s,groupID:first.groupID))
        try store!.rebaseGroup(scope:s,expected:pending,merged:pending.members.map(\.mutation.draft),
                              server:[a:.confirmedAbsent,b:.confirmedAbsent])
        let rebased=try XCTUnwrap(store!.nextReadyGroup(scope:s))
        XCTAssertFalse(rebased.requiresRebase)
        XCTAssertEqual(rebased.mergeAttempts,1)
        XCTAssertEqual(rebased.members[0].mutation.revision,try rev(first,a))
        XCTAssertEqual(rebased.members[0].intent,opaque)
        XCTAssertThrowsError(try store!.rebaseGroup(scope:s,expected:pending,merged:pending.members.map(\.mutation.draft),
                             server:[a:.confirmedAbsent,b:.confirmedAbsent]))
        XCTAssertEqual(try store!.markGroupAttempt(scope:s,groupID:first.groupID).count,2)
    }

    func testMergedPredecessorRetainsDependentAncestorAndServerResolutionDoesNotACK() throws {
        let s=try scope(),p=id("parent",s),a=id("a",s),b=id("b",s),url=try path(),store=try SQLiteStore(url:url)
        let base=row(p,0)
        try store.apply(scope:s,saved:[base],deleted:[],verifiedAt:.now)
        let first=try store.enqueueGroup(scope:s,intents:[intent(row(p,1),.confirmed(changeTag:"base")),
                                                           intent(row(a,1),.absent,absent:true)])
        let second=try store.enqueueGroup(scope:s,intents:[intent(row(p,2),.pending(revision:try rev(first,p))),
                                                            intent(row(b,2),.absent,absent:true)])
        let pending=try XCTUnwrap(store.nextReadyGroup(scope:s))
        try store.rebaseGroup(scope:s,expected:pending,
                              merged:[.init(snapshot:row(p,10)),.init(snapshot:row(a,1))],
                              server:[p:.existing(row(p,9,tag:"other")),a:.confirmedAbsent])
        _=try store.markGroupAttempt(scope:s,groupID:first.groupID)
        try store.acknowledgeGroup(scope:s,groupID:first.groupID,snapshots:[row(p,10,tag:"merged"),row(a,1,tag:"a-tag")],now:.now)
        let dependent=try XCTUnwrap(store.nextReadyGroup(scope:s))
        XCTAssertEqual(dependent.id,second.groupID)
        XCTAssertEqual(dependent.members[0].effectiveAncestor,.record(.init(snapshot:row(p,1))))
        XCTAssertTrue(dependent.requiresRebase)
        XCTAssertThrowsError(try store.markGroupAttempt(scope:s,groupID:second.groupID))
        XCTAssertThrowsError(try store.useServerGroup(scope:s,expected:dependent,server:[p:.existing(row(p,10,tag:"merged"))],now:.now))
        try store.useServerGroup(scope:s,expected:dependent,server:[p:.existing(row(p,10,tag:"merged")),b:.confirmedAbsent],now:.now)
        XCTAssertEqual(try store.pendingCounts(scope:s).count,0)
        XCTAssertEqual(try store.record(scope:s,id:p)?.snapshot,row(p,10,tag:"merged"))
        XCTAssertNil(try store.record(scope:s,id:b))
    }

    private func legacyFixture(_ url:URL,scope:CacheScope,entries:[OutboxEntry],corruptLast:Bool=false) throws {
        // Build an empty local v4 fixture, then recreate a v3 pending table.
        var store:SQLiteStore?=try SQLiteStore(url:url);XCTAssertNotNil(store);store=nil
        try exec(url,"""
            DROP TABLE pending_members; DROP TABLE pending_groups;
            CREATE TABLE pending_writes(scope TEXT NOT NULL,record_name TEXT NOT NULL,record_type TEXT NOT NULL,head_state INTEGER NOT NULL,payload BLOB NOT NULL,PRIMARY KEY(scope,record_name)) WITHOUT ROWID;
            PRAGMA user_version=3;
            """)
        try sql(url){db in
            let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
            for (i,entry) in entries.enumerated(){
                var stmt:OpaquePointer?;guard sqlite3_prepare_v2(db,"INSERT INTO pending_writes VALUES(?,?,?,?,?)",-1,&stmt,nil)==SQLITE_OK,let stmt else{throw CacheError.corruptedStore};defer{sqlite3_finalize(stmt)}
                let draft=entry.head.mutation.draft
                let bytes=corruptLast && i==entries.count-1 ? Data([0,1,2]) : try JSONEncoder().encode(entry)
                guard sqlite3_bind_text(stmt,1,scope.storageKey,-1,transient)==SQLITE_OK,sqlite3_bind_text(stmt,2,draft.id.recordName,-1,transient)==SQLITE_OK,sqlite3_bind_text(stmt,3,draft.recordType,-1,transient)==SQLITE_OK,
                      sqlite3_bind_int(stmt,4,entry.stateCode)==SQLITE_OK,bytes.withUnsafeBytes({sqlite3_bind_blob(stmt,5,$0.baseAddress,Int32(bytes.count),transient)})==SQLITE_OK,sqlite3_step(stmt)==SQLITE_DONE else {throw CacheError.corruptedStore}
            }
        }
    }
    private func legacy(_ id:RecordID,state:PendingState)->OutboxEntry {
        .init(head:.init(mutation:.init(revision:UUID(),draft:.init(snapshot:row(id,1))),base:.existing(row(id,0)),state:state,attempts:1),tail:.init(revision:UUID(),draft:.init(snapshot:row(id,2))))
    }

    func testV3MigrationPreservesAttemptConflictAndTailsExactly() throws {
        let s=try scope(),a=id("a",s),b=id("b",s),url=try path()
        let attempted=legacy(a,state:.reconciling),conflicted=legacy(b,state:.conflict(.serverChanged))
        try legacyFixture(url,scope:s,entries:[attempted,conflicted])
        let store=try SQLiteStore(url:url)
        XCTAssertEqual(try scalar(url,"PRAGMA user_version"),4)
        XCTAssertEqual(try scalar(url,"SELECT count(*) FROM pending_groups"),4)
        XCTAssertEqual(try scalar(url,"SELECT count(*) FROM pending_members"),4)
        XCTAssertEqual(try store.pendingProjection(scope:s,id:a),attempted.projection)
        XCTAssertEqual(try store.pendingProjection(scope:s,id:b),conflicted.projection)
        let head=try XCTUnwrap(store.nextPending(scope:s)?.head);XCTAssertEqual(head,attempted.head)
        try store.acknowledge(scope:s,id:a,revision:head.mutation.revision,snapshot:row(a,1,tag:"ack"),now:.now)
        let next=try XCTUnwrap(store.nextPending(scope:s)?.head)
        XCTAssertEqual(next.mutation,attempted.tail);XCTAssertEqual(next.base,.existing(row(a,1,tag:"ack")));XCTAssertEqual(next.state,.queued)
        XCTAssertEqual(try store.pendingProjection(scope:s,id:b),conflicted.projection)
    }

    func testV3CorruptionRollsBackEntireMigrationAndLiveOlderOwnerBlocksUpgrade() throws {
        let s=try scope(),a=id("a",s),b=id("b",s),url=try path()
        try legacyFixture(url,scope:s,entries:[legacy(a,state:.reconciling),legacy(b,state:.conflict(.serverChanged))],corruptLast:true)
        XCTAssertThrowsError(try SQLiteStore(url:url))
        XCTAssertEqual(try scalar(url,"PRAGMA user_version"),3);XCTAssertEqual(try scalar(url,"SELECT count(*) FROM pending_writes"),2)
        XCTAssertEqual(try scalar(url,"SELECT count(*) FROM sqlite_master WHERE name='pending_groups'"),0)
        let otherURL=try path();try legacyFixture(otherURL,scope:s,entries:[legacy(a,state:.reconciling)])
        let fd=open(otherURL.path+".owner-lock",O_RDWR|O_NOFOLLOW);XCTAssertGreaterThanOrEqual(fd,0);guard fd>=0 else{return};defer{close(fd)}
        XCTAssertEqual(flock(fd,LOCK_SH|LOCK_NB),0)
        XCTAssertThrowsError(try SQLiteStore(url:otherURL)){XCTAssertEqual($0 as? CacheError,.storeInUse)}
        XCTAssertEqual(try scalar(otherURL,"PRAGMA user_version"),3)
        XCTAssertEqual(flock(fd,LOCK_UN),0)
        let migrated=try SQLiteStore(url:otherURL);XCTAssertEqual(try migrated.pendingCounts(scope:s).count,1)
    }
    func testBoundedEnvelopeAndCorruptParticipantIndexFailClosed() throws {
        let s=try scope(),a=id("a",s),b=id("b",s),url=try path(),store=try SQLiteStore(url:url)
        let huge=RecordSnapshot(id:b,recordType:"Example",fields:["blob":.data(Data(repeating:0,count:1_048_576))])
        XCTAssertThrowsError(try store.enqueueGroup(scope:s,intents:[intent(row(a,1),.absent,absent:true),intent(huge,.absent,absent:true)])){XCTAssertEqual($0 as? CacheError,.limitExceeded)}
        XCTAssertEqual(try store.pendingCounts(scope:s).count,0)
        _=try store.enqueueGroup(scope:s,intents:[intent(row(a,1),.absent,absent:true),intent(row(b,2),.absent,absent:true)])
        try exec(url,"DELETE FROM pending_members WHERE record_name='b';")
        XCTAssertThrowsError(try store.pendingProjection(scope:s,id:a)){XCTAssertEqual($0 as? CacheError,.corruptedStore)}
        XCTAssertThrowsError(try store.effectiveIDs(scope:s,type:"Example",after:nil,limit:100)){XCTAssertEqual($0 as? CacheError,.corruptedStore)}
        XCTAssertEqual(try scalar(url,"SELECT count(*) FROM pending_groups"),1,"corruption must not erase durable values")
    }

    func testWholeAcknowledgementRollbackKeepsBothGroupsAndOldReplica() throws {
        let s=try scope(),p=id("fence",s),a=id("a",s),b=id("b",s),url=try path(),store=try SQLiteStore(url:url)
        let base=row(p,0);try store.apply(scope:s,saved:[base],deleted:[],verifiedAt:.now)
        let first=try store.enqueueGroup(scope:s,intents:[intent(base,.confirmed(changeTag:"base")),intent(row(a,1),.absent,absent:true)])
        let second=try store.enqueueGroup(scope:s,intents:[intent(base,.pending(revision:try rev(first,p))),intent(row(b,2),.absent,absent:true)])
        _=try store.markGroupAttempt(scope:s,groupID:first.groupID)
        try exec(url,"CREATE TRIGGER synthetic_ack_failure BEFORE DELETE ON pending_groups BEGIN SELECT RAISE(ABORT,'synthetic'); END;")
        XCTAssertThrowsError(try store.acknowledgeGroup(scope:s,groupID:first.groupID,snapshots:[row(p,0,tag:"new"),row(a,1,tag:"new-a")],now:.now))
        XCTAssertEqual(try store.record(scope:s,id:p)?.snapshot,base);XCTAssertNil(try store.record(scope:s,id:a))
        XCTAssertEqual(try store.pendingProjection(scope:s,id:p)?.revision,try rev(second,p))
        XCTAssertEqual(try store.pendingProjection(scope:s,id:b)?.state,.reconciling)
        XCTAssertThrowsError(try store.markGroupAttempt(scope:s,groupID:second.groupID))
        try exec(url,"DROP TRIGGER synthetic_ack_failure;")
        try store.acknowledgeGroup(scope:s,groupID:first.groupID,snapshots:[row(p,0,tag:"new"),row(a,1,tag:"new-a")],now:.now)
        XCTAssertEqual(try store.pendingProjection(scope:s,id:b)?.state,.queued)
        XCTAssertEqual(try store.pendingCounts(scope:s).count,2)
    }

}
