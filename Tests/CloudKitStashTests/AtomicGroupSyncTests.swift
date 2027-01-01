// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation
import XCTest
@testable import CloudKitStash

/// Typed test transport simulates one atomic native outcome. No SDK account,
/// record request, credentials or real CloudKit access occurs in this suite.
private actor GroupFixture: CloudAtomicWriteBackend {
    enum Mode: Sendable {case normal,failBeforeCommit,commitThenLoseReply,definiteRejection,definiteRejectionOnce,malformedReply,holdAfterCommit}
    enum Failure: Error {case offline,lostReply,unexpectedSingleton}
    var scope:CacheScope,rows:[RecordID:RecordSnapshot]=[:],mode:Mode = .normal
    var calls:[[RecordSaveRequest]]=[],singletonCalls=0,fetchCount=0,atomicCapability=true
    var singletonLoseReply=false
    var continuation:CheckedContinuation<Void,Never>?
    init(_ scope:CacheScope){self.scope=scope}
    func verifiedScope() async throws -> CacheScope {scope}
    func setScope(_ scope:CacheScope){self.scope=scope}
    func seed(_ snapshot:RecordSnapshot){rows[snapshot.id]=snapshot}
    func setMode(_ value:Mode){mode=value}
    func setAtomic(_ value:Bool){atomicCapability=value}
    func setSingletonLoseReply(_ value:Bool){singletonLoseReply=value}
    func log()->[[RecordSaveRequest]]{calls}
    func singleCount()->Int{singletonCalls}
    func fetched()->Int{fetchCount}
    func remote(_ id:RecordID)->RecordSnapshot?{rows[id]}
    func entered()->Bool{continuation != nil}
    func resume(){continuation?.resume();continuation=nil}
    func fetchRecord(id:RecordID,scope:CacheScope) async throws -> BackendRecord {
        fetchCount+=1
        guard self.scope==scope else {throw Failure.offline}
        if let row=rows[id]{return .record(.init(snapshot:row,completeness:.complete))}
        return .confirmedMissing(id)
    }
    func saveRecord(_ request:RecordSaveRequest,scope:CacheScope) async throws -> ConfirmedRecord {
        singletonCalls+=1
        guard self.scope==scope,case .existing(let base)=request.base,rows[request.draft.id]?.changeTag==base.changeTag else {throw Failure.unexpectedSingleton}
        let draft=request.draft, saved=RecordSnapshot(id:draft.id,recordType:draft.recordType,changeTag:"singleton-\(singletonCalls)",fields:draft.fields)
        rows[draft.id]=saved
        if singletonLoseReply {throw Failure.lostReply}
        return .init(snapshot:saved,completeness:.complete)
    }
    func supportsAtomicWrites(scope:CacheScope) async throws -> Bool {atomicCapability}
    func modifyRecords(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope) async throws -> NativeRecordModificationResult {
        // Tests exercise the typed confirmation boundary; native SDK-shaped
        // result decoding is verified separately with pure CKRecord fixtures.
        throw Failure.unexpectedSingleton
    }
    func commitGroup(saving:[RecordSaveRequest],scope:CacheScope) async throws -> AtomicGroupCommitResult {
        guard self.scope==scope else {throw Failure.offline}
        calls.append(saving);let selected=mode
        if selected == .failBeforeCommit {throw Failure.offline}
        var conflicts:[RecordID:GroupMemberFailure]=[:]
        if selected == .definiteRejection || selected == .definiteRejectionOnce, let first=saving.first {
            conflicts[first.draft.id] = .conflict(.conditionalSaveRejected)
            if selected == .definiteRejectionOnce {mode = .normal}
        }
        for request in saving {
            switch request.base {
            case .existing(let base):if rows[request.draft.id]?.changeTag != base.changeTag {conflicts[request.draft.id] = .conflict(.conditionalSaveRejected)}
            case .confirmedAbsent:if rows[request.draft.id] != nil {conflicts[request.draft.id] = .conflict(.recordAlreadyExists)}
            }
        }
        if !conflicts.isEmpty {
            for request in saving where conflicts[request.draft.id]==nil {conflicts[request.draft.id] = .abortedPeer}
            return .rejected(conflicts)
        }
        // One synthetic atomic transaction: all rows written before any await.
        let confirmations=saving.map{request -> ConfirmedRecord in
            let draft=request.draft
            let saved=RecordSnapshot(id:draft.id,recordType:draft.recordType,changeTag:"commit-\(calls.count)-\(draft.id.recordName)",fields:draft.fields)
            rows[draft.id]=saved
            return .init(snapshot:saved,completeness:.complete)
        }
        if selected == .commitThenLoseReply {throw Failure.lostReply}
        if selected == .malformedReply {return .committed(Array(confirmations.prefix(1)))}
        if selected == .holdAfterCommit {await withCheckedContinuation{continuation=$0}}
        return .committed(confirmations)
    }
}

/// Exercises the default Native SDK-shaped result adapter through the same
/// coordinator. Only synthetic per-ID CKError objects, never a CKDatabase.
private actor NativeRejectionFixture: CloudAtomicWriteBackend {
    let scope:CacheScope,rows:[RecordID:RecordSnapshot]
    var batches=0,singles=0
    init(_ scope:CacheScope,_ rows:[RecordID:RecordSnapshot]){self.scope=scope;self.rows=rows}
    func verifiedScope() async throws -> CacheScope {scope}
    func fetchRecord(id:RecordID,scope:CacheScope) async throws -> BackendRecord {
        if let row=rows[id]{return .record(.init(snapshot:row,completeness:.complete))};return .confirmedMissing(id)
    }
    func saveRecord(_ request:RecordSaveRequest,scope:CacheScope) async throws -> ConfirmedRecord {singles+=1;throw CacheError.invalidRecord}
    func supportsAtomicWrites(scope:CacheScope) async throws -> Bool {true}
    func modifyRecords(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope) async throws -> NativeRecordModificationResult {
        guard saving.count==2,deleting.isEmpty else {throw CacheError.invalidRecord}
        batches+=1
        return ([saving[0].draft.id.cloudKitID:.failure(CKError(.serverRecordChanged)),saving[1].draft.id.cloudKitID:.failure(CKError(.batchRequestFailed))],[:])
    }
    func counts()->(Int,Int){(batches,singles)}
}

@MainActor final class AtomicGroupSyncTests:XCTestCase {
    private func scope(_ account:String="fixture-group")throws->CacheScope {
        try .init(container:"iCloud.example.group",environment:.development,accountRecordName:account,zoneName:"FixtureZone",zoneOwnerName:"FixtureOwner")
    }
    private func id(_ name:String,_ s:CacheScope)->RecordID {.init(recordName:name,zoneName:s.zoneName,zoneOwnerName:s.zoneOwnerName)}
    private func row(_ id:RecordID,_ value:Int64,tag:String="base")->RecordSnapshot {.init(id:id,recordType:"Example",changeTag:tag,fields:["value":.integer(value)])}
    private func intent(_ row:RecordSnapshot,_ expected:LocalSaveExpectation)->OnlineSaveIntent {.init(draft:.init(snapshot:row),expectation:expected)}
    private func path()throws->URL {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitStashAtomicGroupSyncSynthetic-\(UUID())")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]);addTeardownBlock{try FileManager.default.removeItem(at:dir)};return dir.appendingPathComponent("store.sqlite")
    }
    private func open(_ url:URL,_ fake:GroupFixture,_ s:CacheScope,exclusive:Bool=true)async throws->(CloudKitStash,CacheSession) {
        let cache=try CloudKitStash(fileURL:url,backend:fake,writeMode:.enabled,exclusiveOwner:exclusive)
        return(cache,try await cache.activate(expected:s))
    }
    private func pending(_ c:CloudKitStash,_ session:CacheSession,_ id:RecordID)async throws->PendingRecord {
        guard case .pending(let row)=try await c.record(id:id,session:session) else {throw CacheError.corruptedStore};return row
    }
    private func confirmed(_ c:CloudKitStash,_ session:CacheSession,_ id:RecordID)async throws->RecordSnapshot {
        switch try await c.record(id:id,session:session){case .confirmed(.hit(let row)),.confirmed(.stale(let row)):return row.snapshot;default:throw CacheError.corruptedStore}
    }
    private func refresh(_ c:CloudKitStash,_ session:CacheSession,_ ids:[RecordID])async throws {for id in ids{_=try await c.refresh(id:id,session:session)}}
    private func waitForSend(_ fake:GroupFixture)async throws {
        for _ in 0..<200{if await fake.entered(){return};try await Task.sleep(for:.milliseconds(5))};await fake.resume();throw CacheError.refreshInProgress
    }

    func testExactWholeGroupNoopFenceAndSuccessorUsesExactAcknowledgedBase()async throws {
        let s=try scope(),p=id("fence",s),a=id("a",s),b=id("b",s),url=try path(),fake=GroupFixture(s)
        for id in [p,a,b]{await fake.seed(row(id,0))}
        let (cache,session)=try await open(url,fake,s);try await refresh(cache,session,[p,a,b])
        let first=try await cache.stageAtomicGroup(saving:[intent(row(p,0),.confirmed(changeTag:"base")),intent(row(a,1),.confirmed(changeTag:"base"))],session:session)
        await fake.setMode(.holdAfterCommit)
        let sending=Task{try await cache.synchronize(session:session,maxMutations:1)};try await waitForSend(fake)
        let second=try await cache.stageAtomicGroup(saving:[intent(row(p,0),.pending(revision:try XCTUnwrap(first.revisions[p]))),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
        let projected=try await pending(cache,session,b);XCTAssertEqual(projected.state,.reconciling)
        await fake.setMode(.normal);await fake.resume()
        let firstResult=try await sending.value;XCTAssertEqual(firstResult.acknowledged,2);XCTAssertEqual(firstResult.outcome,.morePending)
        let next=try await pending(cache,session,p);XCTAssertEqual(next.revision,second.revisions[p]);XCTAssertEqual(next.state,.queued)
        let nextResult=try await cache.synchronize(session:session);XCTAssertEqual(nextResult.acknowledged,2);XCTAssertEqual(nextResult.outcome,.complete)
        let calls=await fake.log();XCTAssertEqual(calls.count,2);XCTAssertEqual(calls[0].map(\.draft.id),[p,a]);XCTAssertEqual(calls[1].map(\.draft.id),[p,b])
        guard case .existing(let actual)=calls[1][0].base else{XCTFail("missing exact predecessor base");return}
        XCTAssertEqual(actual.changeTag,"commit-1-fence");XCTAssertEqual(actual.fields["value"],.integer(0))
        let av=try await confirmed(cache,session,a),bv=try await confirmed(cache,session,b);XCTAssertEqual(av.fields["value"],.integer(1));XCTAssertEqual(bv.fields["value"],.integer(2))
        let singles=await fake.singleCount();XCTAssertEqual(singles,0)
    }

    func testBeforeCommitFailureRetriesOnlyWholeOriginalBaseAfterRestart()async throws {
        let s=try scope(),p=id("fence",s),a=id("a",s),url=try path(),fake=GroupFixture(s)
        for id in [p,a]{await fake.seed(row(id,0))}
        var cache:CloudKitStash?=try CloudKitStash(fileURL:url,backend:fake,writeMode:.enabled,exclusiveOwner:true)
        var session=try await cache!.activate(expected:s);try await refresh(cache!,session,[p,a])
        let receipt=try await cache!.stageAtomicGroup(saving:[intent(row(p,0),.confirmed(changeTag:"base")),intent(row(a,3),.confirmed(changeTag:"base"))],session:session)
        await fake.setMode(.failBeforeCommit);let failed=try await cache!.synchronize(session:session);XCTAssertEqual(failed.outcome,.deferred)
        let pendingA=try await pending(cache!,session,a);XCTAssertEqual(pendingA.state,.reconciling);XCTAssertEqual(pendingA.revision,receipt.revisions[a])
        await cache!.deactivate();cache=nil;cache=try CloudKitStash(fileURL:url,backend:fake,writeMode:.enabled,exclusiveOwner:true);session=try await cache!.activate(expected:s)
        await fake.setMode(.normal);let done=try await cache!.synchronize(session:session);XCTAssertEqual(done.acknowledged,2)
        let calls=await fake.log();XCTAssertEqual(calls.count,2);XCTAssertEqual(calls[0],calls[1]);XCTAssertEqual(calls[0].count,2)
    }

    func testLostAcknowledgementConvergedValuesDoNotResolveDependentGroup()async throws {
        let s=try scope(),p=id("fence",s),a=id("a",s),b=id("b",s),url=try path(),fake=GroupFixture(s)
        for id in [p,a,b]{await fake.seed(row(id,0))}
        var cache:CloudKitStash?=try CloudKitStash(fileURL:url,backend:fake,writeMode:.enabled,exclusiveOwner:true)
        var session=try await cache!.activate(expected:s);try await refresh(cache!,session,[p,a,b])
        let first=try await cache!.stageAtomicGroup(saving:[intent(row(p,0),.confirmed(changeTag:"base")),intent(row(a,4),.confirmed(changeTag:"base"))],session:session)
        _=try await cache!.stageAtomicGroup(saving:[intent(row(p,0),.pending(revision:try XCTUnwrap(first.revisions[p]))),intent(row(b,5),.confirmed(changeTag:"base"))],session:session)
        await fake.setMode(.commitThenLoseReply);let failed=try await cache!.synchronize(session:session);XCTAssertEqual(failed.outcome,.deferred)
        await cache!.deactivate();cache=nil;cache=try CloudKitStash(fileURL:url,backend:fake,writeMode:.enabled,exclusiveOwner:true);session=try await cache!.activate(expected:s)
        await fake.setMode(.normal);let reconciled=try await cache!.synchronize(session:session)
        XCTAssertEqual(reconciled.outcome,.conflicts);XCTAssertEqual(reconciled.acknowledged,0)
        for id in [p,a,b]{let value=try await pending(cache!,session,id);XCTAssertEqual(value.state,.conflict(.ambiguousGroupOutcome))}
        let calls=await fake.log(),remoteA=await fake.remote(a),remoteB=await fake.remote(b);XCTAssertEqual(calls.count,1);XCTAssertEqual(remoteA?.fields["value"],.integer(4));XCTAssertEqual(remoteB?.fields["value"],.integer(0))
    }

    func testUncertainCreationAndNoopOnlyFenceNeverResurrect()async throws {
        for useFence in [false,true] {
            let s=try scope(),p=id("fence",s),a=id("a",s),url=try path(),fake=GroupFixture(s)
            if useFence {await fake.seed(row(p,0))}
            let (cache,session)=try await open(url,fake,s);try await refresh(cache,session,[p,a])
            _=try await cache.stageAtomicGroup(saving:[intent(row(p,0),useFence ? .confirmed(changeTag:"base") : .absent),intent(row(a,1),.absent)],session:session)
            await fake.setMode(.failBeforeCommit);let failed=try await cache.synchronize(session:session);XCTAssertEqual(failed.outcome,.deferred)
            await fake.setMode(.normal);let blocked=try await cache.synchronize(session:session);XCTAssertEqual(blocked.outcome,.conflicts)
            let calls=await fake.log(),remote=await fake.remote(a);XCTAssertEqual(calls.count,1);XCTAssertNil(remote)
            let projection=try await pending(cache,session,a);XCTAssertEqual(projection.state,.conflict(.ambiguousGroupOutcome))
        }
    }

    func testDefinitiveRejectionAndMalformedAckPreserveAllPending()async throws {
        for selected in [GroupFixture.Mode.definiteRejection,.malformedReply] {
            let s=try scope(),a=id("a",s),b=id("b",s),url=try path(),fake=GroupFixture(s)
            await fake.seed(row(a,0));await fake.seed(row(b,0));let (cache,session)=try await open(url,fake,s);try await refresh(cache,session,[a,b])
            let receipt=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
            await fake.setMode(selected);let result=try await cache.synchronize(session:session)
            XCTAssertEqual(result.acknowledged,0)
            for id in [a,b]{let value=try await pending(cache,session,id);XCTAssertEqual(value.state,selected == .definiteRejection ? .conflict(.conditionalSaveRejected) : .reconciling)}
            let causes=try await cache.groupMemberFailures(groupID:receipt.groupID,session:session)
            if selected == .definiteRejection {XCTAssertEqual(causes?[try XCTUnwrap(receipt.revisions[a])],.conflict(.conditionalSaveRejected));XCTAssertEqual(causes?[try XCTUnwrap(receipt.revisions[b])],.abortedPeer)}
            else {XCTAssertNil(causes)}
            let calls=await fake.log();XCTAssertEqual(calls.count,1);XCTAssertEqual(calls[0].count,2)
            if selected == .malformedReply {await fake.setMode(.normal);let blocked=try await cache.synchronize(session:session);XCTAssertEqual(blocked.outcome,.conflicts);let after=await fake.log();XCTAssertEqual(after.count,1)}
        }
    }

    func testAccountSwitchDuringDispatchCannotPublishOldAccountResponse()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),url=try path(),fake=GroupFixture(s)
        await fake.seed(row(a,0));await fake.seed(row(b,0));let (cache,session)=try await open(url,fake,s);try await refresh(cache,session,[a,b])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
        await fake.setMode(.holdAfterCommit);let task=Task{try await cache.synchronize(session:session)};try await waitForSend(fake)
        let other=try scope("other-fixture-account");await fake.setScope(other);await fake.resume()
        do{_=try await task.value;XCTFail("old response published")}catch{}
        let otherSession=try await cache.activate(expected:other);let count=try await cache.localWriteStatus(session:otherSession);XCTAssertEqual(count.pendingRecords,0)
        await fake.setScope(s);let again=try await cache.activate(expected:s);let value=try await pending(cache,again,a);XCTAssertEqual(value.state,.reconciling)
        await fake.setMode(.normal);let result=try await cache.synchronize(session:again);XCTAssertEqual(result.outcome,.conflicts)
        let calls=await fake.log();XCTAssertEqual(calls.count,1)
    }

    func testAdmissionRequiresExclusiveOwnerAndMissingAtomicCapabilitySendsNothing()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        await fake.seed(row(a,0));await fake.seed(row(b,0))
        let (shared,sharedLease)=try await open(path(),fake,s,exclusive:false);try await refresh(shared,sharedLease,[a,b])
        let intents=[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))]
        do{_=try await shared.stageAtomicGroup(saving:intents,session:sharedLease);XCTFail("shared owner admitted group")}catch{XCTAssertEqual(error as? CacheError,.exclusiveOwnerRequired)}
        let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,[a,b]);_=try await cache.stageAtomicGroup(saving:intents,session:session)
        await fake.setAtomic(false);let result=try await cache.synchronize(session:session);XCTAssertEqual(result.outcome,.conflicts)
        let calls=await fake.log();XCTAssertTrue(calls.isEmpty)
    }

    func testPureNativeResultClassifierRequiresExactStalePeerAndRejectsMixedUnversionedSuccess()throws {
        let s=try scope(),a=id("a",s),b=id("b",s)
        let requests=[a,b].map{RecordSaveRequest(revision:UUID(),draft:.init(snapshot:row($0,1)),base:.existing(row($0,0)))}
        let stale=CKError(.serverRecordChanged),peer=CKError(.batchRequestFailed)
        let outcome=try classifyAtomicGroupResponse(([a.cloudKitID:.failure(stale),b.cloudKitID:.failure(peer)],[:]),requests:requests,scope:s)
        guard case .rejected(let causes)=outcome else{XCTFail("not rejection");return};XCTAssertEqual(causes[a],.conflict(.conditionalSaveRejected));XCTAssertEqual(causes[b],.abortedPeer)
        let partial=CKError(.partialFailure,userInfo:[CKPartialErrorsByItemIDKey:[a.cloudKitID:stale,b.cloudKitID:peer]])
        XCTAssertEqual(classifyAtomicGroupError(partial,ids:[a,b]),causes)
        XCTAssertEqual(classifyAtomicGroupError(stale,ids:[a,b]),[:])
        XCTAssertNil(classifyAtomicGroupError(CKError(.networkFailure),ids:[a,b]))
        let native=CKRecord(recordType:"Example",recordID:b.cloudKitID);native["value"]=NSNumber(value:1)
        XCTAssertThrowsError(try classifyAtomicGroupResponse(([a.cloudKitID:.failure(stale),b.cloudKitID:.success(native)],[:]),requests:requests,scope:s))
        let another=CKRecord(recordType:"Example",recordID:a.cloudKitID);another["value"]=NSNumber(value:1)
        XCTAssertThrowsError(try classifyAtomicGroupResponse(([a.cloudKitID:.success(another),b.cloudKitID:.success(native)],[:]),requests:requests,scope:s))
        XCTAssertThrowsError(try classifyAtomicGroupResponse(([a.cloudKitID:.failure(peer),b.cloudKitID:.failure(peer)],[:]),requests:requests,scope:s))
    }
    func testActualAttemptCapAndCancelledAfterDispatchStayDurable()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        await fake.seed(row(a,0));await fake.seed(row(b,0));let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,[a,b])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
        await fake.setMode(.failBeforeCommit)
        for _ in 0..<CloudKitStash.maximumSendAttempts {let result=try await cache.synchronize(session:session);XCTAssertEqual(result.outcome,.deferred)}
        let capped=try await cache.synchronize(session:session);XCTAssertEqual(capped.outcome,.conflicts)
        let log=await fake.log();XCTAssertEqual(log.count,CloudKitStash.maximumSendAttempts)
        let value=try await pending(cache,session,a);XCTAssertEqual(value.state,.conflict(.retryLimit))

        let other=GroupFixture(s);await other.seed(row(a,0));await other.seed(row(b,0));let (cancelCache,lease)=try await open(path(),other,s);try await refresh(cancelCache,lease,[a,b])
        _=try await cancelCache.stageAtomicGroup(saving:[intent(row(a,3),.confirmed(changeTag:"base")),intent(row(b,4),.confirmed(changeTag:"base"))],session:lease)
        await other.setMode(.holdAfterCommit);let task=Task{try await cancelCache.synchronize(session:lease)};try await waitForSend(other)
        task.cancel();await other.resume();do{_=try await task.value;XCTFail("cancelled acknowledgement published")}catch{}
        let restored=try await cancelCache.activate(expected:s);let retained=try await pending(cancelCache,restored,a);XCTAssertEqual(retained.state,.reconciling)
        await other.setMode(.normal);let deferred=try await cancelCache.synchronize(session:restored);XCTAssertEqual(deferred.outcome,.conflicts)
        let sends=await other.log();XCTAssertEqual(sends.count,1)
    }

    func testSingletonDependencyDoesNotBypassCausalGroupFence()async throws {
        let s=try scope(),p=id("fence",s),a=id("a",s)
        for loseReply in [false,true] {
            let fake=GroupFixture(s);await fake.seed(row(p,0));await fake.seed(row(a,0))
            let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,[p,a])
            let predecessor=try await cache.save(.init(snapshot:row(p,0)),completeness:.complete,expectation:.confirmed(changeTag:"base"),session:session)
            _=try await cache.stageAtomicGroup(saving:[intent(row(p,0),.pending(revision:predecessor.revision)),intent(row(a,1),.confirmed(changeTag:"base"))],session:session)
            await fake.setSingletonLoseReply(loseReply)
            let first=try await cache.synchronize(session:session,maxMutations:1)
            let sends=await fake.singleCount();XCTAssertEqual(sends,1,"unchanged predecessor must really CAS")
            await fake.setSingletonLoseReply(false)
            let result=try await cache.synchronize(session:session)
            let groups=await fake.log()
            if loseReply {
                XCTAssertEqual(first.outcome,.deferred);XCTAssertEqual(result.outcome,.conflicts);XCTAssertTrue(groups.isEmpty)
                let child=try await pending(cache,session,a);XCTAssertEqual(child.state,.conflict(.ambiguousGroupOutcome))
            } else {
                XCTAssertEqual(first.acknowledged,1);XCTAssertEqual(result.acknowledged,2);XCTAssertEqual(groups.count,1)
                guard case .existing(let exact)=groups[0][0].base else {XCTFail("missing confirmed singleton fence");return}
                XCTAssertEqual(exact.changeTag,"singleton-1")
            }
        }
    }

    func testDefaultTransportUsesOneNativeShapedRequestAndStoresPerMemberStaleEvidence()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),url=try path()
        let fake=NativeRejectionFixture(s,[a:row(a,0),b:row(b,0)])
        let cache=try CloudKitStash(fileURL:url,backend:fake,writeMode:.enabled,exclusiveOwner:true),session=try await cache.activate(expected:s)
        try await refresh(cache,session,[a,b])
        let receipt=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
        let result=try await cache.synchronize(session:session),counts=await fake.counts()
        XCTAssertEqual(result.outcome,.conflicts);XCTAssertEqual(counts.0,1);XCTAssertEqual(counts.1,0)
        let evidence=try await cache.groupMemberFailures(groupID:receipt.groupID,session:session)
        XCTAssertEqual(evidence?[try XCTUnwrap(receipt.revisions[a])],.conflict(.conditionalSaveRejected))
        XCTAssertEqual(evidence?[try XCTUnwrap(receipt.revisions[b])],.abortedPeer)
    }

    func testSDKGroupedWriteBackOptInLocalAcceptanceAndExactReceiptStatus()async throws {
        let s=try scope(),p=id("fence",s),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        for id in [p,a,b]{await fake.seed(row(id,0))}
        let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,[p,a,b])
        let legacy=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.cacheOnly,writePolicy:.writeBack)
        let lp=try await legacy.record(for:p.cloudKitID),la=try await legacy.record(for:a.cloudKitID)
        do{_=try await legacy.modifyRecords(saving:[lp,la],deleting:[]);XCTFail("legacy unexpectedly admitted group")}catch{XCTAssertEqual(error as? CacheError,.notImplemented)}
        let db=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.cacheOnly,writePolicy:.writeBack,onlineAtomicOperations:.allowed,atomicWriteBackGroups:.enabled)
        let original=try await db.record(for:a.cloudKitID),pValue=try await db.record(for:p.cloudKitID)
        let before=await fake.fetched(),edit=try await db.editableCopy(of:original)
        XCTAssertFalse(original === edit);XCTAssertNil(edit.recordChangeTag);edit["value"]=NSNumber(value:1)
        let local=try await db.modifyRecords(saving:[pValue,edit],deleting:[],savePolicy:.ifServerRecordUnchanged,atomically:true)
        XCTAssertEqual(local.saveResults.count,2);XCTAssertTrue(local.deleteResults.isEmpty)
        let returned=try XCTUnwrap(local.saveResults[a.cloudKitID]?.get());XCTAssertNil(returned.recordChangeTag);XCTAssertEqual((returned["value"] as? NSNumber)?.int64Value,1)
        let firstReceipt=try await db.pendingAtomicGroup(for:returned);XCTAssertEqual(firstReceipt?.memberRevisions.count,2)
        XCTAssertEqual((original["value"] as? NSNumber)?.int64Value,0)
        let calls=await fake.log(),fetch=await fake.fetched();XCTAssertTrue(calls.isEmpty);XCTAssertEqual(fetch,before)
        let pNext=try await db.record(for:p.cloudKitID),bValue=try await db.record(for:b.cloudKitID);bValue["value"]=NSNumber(value:2)
        let accepted=try await db.saveAtomicGroup([pNext,bValue]);XCTAssertEqual(accepted.receipt.memberRevisions.count,2);XCTAssertEqual(accepted.records.count,2)
        for record in accepted.records.values {XCTAssertNil(record.recordChangeTag)}
        let status=try await db.syncStatus(for:accepted.receipt);XCTAssertEqual(status,.pending(state:.queued,memberFailures:[:]))
        do{_=try await db.deleteRecord(withID:b.cloudKitID);XCTFail("pending local group bypassed online delete guard")}catch{XCTAssertEqual(error as? CacheError,.pendingWork)}
        let synced=try await db.synchronize();XCTAssertEqual(synced.acknowledged,4)
        let noHistory=try await db.syncStatus(for:accepted.receipt);XCTAssertEqual(noHistory,.notPending)
        let absentReceipt=try await db.pendingAtomicGroup(for:returned);XCTAssertNil(absentReceipt)
        let logs=await fake.log();XCTAssertEqual(logs.count,2);XCTAssertEqual(logs[0].map(\.draft.id),[p,a]);XCTAssertEqual(logs[1].map(\.draft.id),[p,b])
    }

    func testSDKGroupInvalidMemberStaleCopyAndCancellationAreAllOrNothing()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),c=id("c",s),fake=GroupFixture(s)
        await fake.seed(row(a,0));await fake.seed(row(b,0));let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,[a,b])
        let db=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.cacheOnly,writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
        let aRecord=try await db.record(for:a.cloudKitID),bRecord=try await db.record(for:b.cloudKitID)
        let staleCopy=try await db.editableCopy(of:aRecord);aRecord["value"]=NSNumber(value:1)
        let arbitrary=CKRecord(recordType:"Example",recordID:c.cloudKitID);arbitrary["value"]=NSNumber(value:1)
        do{_=try await db.editableCopy(of:arbitrary);XCTFail("arbitrary object imported witness")}catch{XCTAssertEqual(error as? CacheError,.unverifiedWriteBase)}
        let foreignFacade=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.cacheOnly,writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
        do{_=try await foreignFacade.editableCopy(of:bRecord);XCTFail("foreign facade imported witness")}catch{XCTAssertEqual(error as? CacheError,.unverifiedWriteBase)}
        do{_=try await db.saveAtomicGroup([aRecord,arbitrary]);XCTFail("unverified absent accepted")}catch{XCTAssertEqual(error as? CacheError,.unverifiedWriteBase)}
        do{_=try await db.saveAtomicGroup([aRecord,aRecord]);XCTFail("duplicate accepted")}catch{XCTAssertEqual(error as? CacheError,.duplicateIdentifier)}
        let cancelled=Task{ withUnsafeCurrentTask{$0?.cancel()};return try await db.saveAtomicGroup([aRecord,bRecord]) }
        do{_=try await cancelled.value;XCTFail("cancelled group accepted")}catch{XCTAssertTrue(error is CancellationError)}
        let empty=try await db.syncStatus();XCTAssertEqual(empty.pendingRecords,0)
        _=try await db.save(aRecord) // staleCopy now references an old local witness
        bRecord["value"]=NSNumber(value:2)
        do{_=try await db.saveAtomicGroup([staleCopy,bRecord]);XCTFail("stale member accepted")}catch{XCTAssertEqual(error as? CacheError,.staleLocalRevision)}
        let current=try await db.syncStatus();XCTAssertEqual(current.pendingRecords,1)
        let bLocal=try await db.record(for:b.cloudKitID);XCTAssertEqual((bLocal["value"] as? NSNumber)?.intValue,0)
        let calls=await fake.log();XCTAssertTrue(calls.isEmpty)
    }

    func testSDKGroupReceiptScopedConflictEvidenceAndNoForeignAccount()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        await fake.seed(row(a,0));await fake.seed(row(b,0));let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,[a,b])
        let db=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.cacheOnly,writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
        let aa=try await db.record(for:a.cloudKitID),bb=try await db.record(for:b.cloudKitID);aa["value"]=NSNumber(value:1);bb["value"]=NSNumber(value:2)
        let accepted=try await db.saveAtomicGroup([aa,bb]);await fake.setMode(.definiteRejection);_=try await db.synchronize()
        let value=try await db.syncStatus(for:accepted.receipt)
        XCTAssertEqual(value,.pending(state:.conflict(.conditionalSaveRejected),memberFailures:[a:.conflict(.conditionalSaveRejected),b:.abortedPeer]))
        let other=try scope("different");await db.deactivate();await fake.setScope(other)
        let otherFacade=try await CloudKitStashDatabase.connect(cache:cache,expectedScope:other,writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
        do{_=try await otherFacade.syncStatus(for:accepted.receipt);XCTFail("old receipt exposed across account")}catch{XCTAssertEqual(error as? CacheError,.invalidScope)}
    }

    func testConfigurationRequiresExclusiveWriteBackWithoutChangingLegacyOnlineDefaults()async throws {
        let s=try scope(),fake=GroupFixture(s)
        let shared=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:false)
        do{_=try await CloudKitStashDatabase.connect(cache:shared,expectedScope:s,writePolicy:.writeBack,atomicWriteBackGroups:.enabled);XCTFail("shared owner admitted grouped mode")}catch{XCTAssertEqual(error as? CacheError,.exclusiveOwnerRequired)}
        let exclusive=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true)
        do{_=try await CloudKitStashDatabase.connect(cache:exclusive,expectedScope:s,writePolicy:.writeThrough,atomicWriteBackGroups:.enabled);XCTFail("writeThrough grouped opt-in accepted")}catch{XCTAssertEqual(error as? CacheError,.notImplemented)}
    }

    func testReceiptOnlyWholeDiscardRejectsDependentsAndOldLeaseThenResolvesTailFirst()async throws {
        let s=try scope(),p=id("fence",s),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        for id in [p,a,b]{await fake.seed(row(id,0))}
        let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,[p,a,b])
        let db=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.cacheOnly,writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
        let p1=try await db.record(for:p.cloudKitID),aValue=try await db.record(for:a.cloudKitID);aValue["value"]=NSNumber(value:1)
        let first=try await db.saveAtomicGroup([p1,aValue])
        let p2=try await db.record(for:p.cloudKitID),bValue=try await db.record(for:b.cloudKitID);bValue["value"]=NSNumber(value:2)
        let second=try await db.saveAtomicGroup([p2,bValue])
        do{try await db.discardAtomicGroup(first.receipt);XCTFail("discarded group with dependent")}catch{XCTAssertEqual(error as? CacheError,.pendingWork)}
        do{try await cache.discardPending(id:p,expectedLatestRevision:try XCTUnwrap(second.receipt.memberRevisions[p]),session:session);XCTFail("split group")}catch{XCTAssertEqual(error as? CacheError,.pendingWork)}
        await db.deactivate()
        let fresh=try await CloudKitStashDatabase.connect(cache:cache,expectedScope:s,writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
        do{try await fresh.discardAtomicGroup(second.receipt);XCTFail("old lease discarded group")}catch{XCTAssertEqual(error as? CacheError,.invalidScope)}
        let effectiveB=try await fresh.record(for:b.cloudKitID),leaf=try await fresh.pendingAtomicGroup(for:effectiveB)
        let currentLeaf=try XCTUnwrap(leaf);XCTAssertEqual(currentLeaf.groupID,second.receipt.groupID);XCTAssertEqual(currentLeaf.memberRevisions,second.receipt.memberRevisions)
        try await fresh.discardAtomicGroup(currentLeaf)
        let absent=try await fresh.syncStatus(for:currentLeaf);XCTAssertEqual(absent,.notPending)
        let priorRecord=try await fresh.record(for:p.cloudKitID),renewed=try await fresh.pendingAtomicGroup(for:priorRecord)
        let prior=try XCTUnwrap(renewed);XCTAssertEqual(prior.groupID,first.receipt.groupID)
        try await fresh.discardAtomicGroup(prior)
        let status=try await fresh.syncStatus();XCTAssertEqual(status.pendingRecords,0)
        let calls=await fake.log(),remoteA=await fake.remote(a),remoteB=await fake.remote(b);XCTAssertTrue(calls.isEmpty);XCTAssertEqual(remoteA?.fields["value"],.integer(0));XCTAssertEqual(remoteB?.fields["value"],.integer(0))
    }

    func testDiscardCannotEraseReconcilingGroupAndNeverUndoesRemoteWrite()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        await fake.seed(row(a,0));await fake.seed(row(b,0));let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,[a,b])
        let db=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.cacheOnly,writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
        let aa=try await db.record(for:a.cloudKitID),bb=try await db.record(for:b.cloudKitID);aa["value"]=NSNumber(value:1);bb["value"]=NSNumber(value:2)
        let accepted=try await db.saveAtomicGroup([aa,bb]);await fake.setMode(.commitThenLoseReply)
        let interrupted=try await db.synchronize();XCTAssertEqual(interrupted.outcome,.deferred)
        do{try await db.discardAtomicGroup(accepted.receipt);XCTFail("discarded uncertain group")}catch{XCTAssertEqual(error as? CacheError,.pendingWork)}
        await fake.setMode(.normal);let conflict=try await db.synchronize();XCTAssertEqual(conflict.outcome,.conflicts)
        try await db.discardAtomicGroup(accepted.receipt)
        let status=try await db.syncStatus(for:accepted.receipt);XCTAssertEqual(status,.notPending)
        let remoteA=await fake.remote(a),remoteB=await fake.remote(b),calls=await fake.log();XCTAssertEqual(calls.count,1);XCTAssertEqual(remoteA?.fields["value"],.integer(1));XCTAssertEqual(remoteB?.fields["value"],.integer(2))
        // Local confirmed rows were invalidated; no false apparent rollback.
        do{_=try await db.record(for:a.cloudKitID);XCTFail("stale confirmed replica exposed")}catch{XCTAssertEqual(error as? CacheError,.cacheMiss)}
    }

    func testBoundedWitnessRegistryKeepsAllNewBatchAndGroupResults()async throws {
        let s=try scope(),ids=(0..<50).map{id("item-\($0)",s)},other=id("older",s),fake=GroupFixture(s)
        for id in ids+[other]{await fake.seed(row(id,0))}
        let (cache,session)=try await open(path(),fake,s);try await refresh(cache,session,ids+[other])
        let db=CloudKitStashDatabase(cache:cache,session:session,readPolicy:.cacheOnly,writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
        // Keep enough older issued objects alive to fill the weak registry.
        var old:[CKRecord]=[]
        for _ in 0..<256{old.append(try await db.record(for:other.cloudKitID))}
        let batch=try await db.records(for:ids.map(\.cloudKitID))
        let inputs=try ids.map{try XCTUnwrap(batch[$0.cloudKitID]?.get())}
        for input in inputs{input["value"]=NSNumber(value:1)}
        let accepted=try await db.saveAtomicGroup(inputs)
        XCTAssertEqual(accepted.records.count,50)
        for input in inputs {
            let returned=try XCTUnwrap(accepted.records[input.recordID])
            let originalReceipt=try await db.pendingAtomicGroup(for:input),copyReceipt=try await db.pendingAtomicGroup(for:returned)
            XCTAssertEqual(originalReceipt,accepted.receipt);XCTAssertEqual(copyReceipt,accepted.receipt)
        }
        withExtendedLifetime(old){}
    }

    private struct RequireIntentMerge: ConflictHandler {
        func merge(_ context:ConflictContext) throws -> ConflictResolution {
            guard context.members.count==2,
                  context.members.contains(where:{$0.intent?.data==Data([42]) && $0.base == .unknown && $0.theirs != .unknown}),
                  context.members.allSatisfy({$0.theirs != .unknown}) else {return .unresolved}
            return .merged(context.members.map(\.ours))
        }
    }

    func testHandlerUsesWholeContextAndExplicitUnverifiedCreation()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        await fake.seed(row(a,9,tag:"existing"));await fake.seed(row(b,0))
        let cache=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true,conflictHandler:RequireIntentMerge())
        let session=try await cache.activate(expected:s)
        try await refresh(cache,session,[b])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.absent),intent(row(b,2),.confirmed(changeTag:"base"))],session:session,
            conflictIntents:[a:ConflictIntent(data:Data([42]))],unverifiedCreationIDs:[a])
        let result=try await cache.synchronize(session:session)
        XCTAssertEqual(result.acknowledged,2)
        let calls=await fake.log()
        XCTAssertEqual(calls.count,1)
        XCTAssertEqual(calls.first?.count,2)
        guard case .existing(let base)?=calls.first?.first?.base else {XCTFail("no verified rebased base");return}
        XCTAssertEqual(base.changeTag,"existing")
    }

    func testTheirsResolvesEntireGroupWithoutRemoteWrite()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        for id in [a,b]{await fake.seed(row(id,0))}
        let cache=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true,conflictHandler:TheirsConflictHandler())
        let session=try await cache.activate(expected:s);try await refresh(cache,session,[a,b])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
        await fake.seed(row(a,9,tag:"other"))
        let result=try await cache.synchronize(session:session)
        XCTAssertEqual(result.acknowledged,0);XCTAssertEqual(result.conflicts,0)
        let calls=await fake.log()
        XCTAssertTrue(calls.isEmpty)
        let observedA=try await confirmed(cache,session,a),observedB=try await confirmed(cache,session,b)
        XCTAssertEqual(observedA.fields["value"],.integer(9));XCTAssertEqual(observedB.fields["value"],.integer(0))
    }

    func testCustomHandlerNeverRetriesUnknownAtomicResponse()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        for id in [a,b]{await fake.seed(row(id,0))}
        let cache=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true,conflictHandler:OursConflictHandler())
        let session=try await cache.activate(expected:s);try await refresh(cache,session,[a,b])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
        await fake.setMode(.failBeforeCommit)
        let first=try await cache.synchronize(session:session)
        XCTAssertEqual(first.outcome,.deferred)
        await fake.setMode(.normal)
        let second=try await cache.synchronize(session:session)
        XCTAssertEqual(second.conflicts,2)
        let calls=await fake.log();XCTAssertEqual(calls.count,1)
    }

    /// Generic opaque integer operation fixture: the engine cannot interpret
    /// the intent, and must preserve its original ancestor across dependencies.
    private final class RelativeHandler: ConflictHandler, @unchecked Sendable {
        private let lock=NSLock()
        private var count=0
        func invoked()->Int {lock.lock();defer{lock.unlock()};return count}
        func merge(_ context:ConflictContext) throws -> ConflictResolution {
            lock.lock();count+=1;lock.unlock()
            var drafts:[RecordDraft]=[]
            for member in context.members {
                guard let intent=member.intent else {
                    guard member.base==member.theirs else{return .unresolved}
                    drafts.append(member.ours);continue
                }
                guard intent.data.count==1,let delta=intent.data.first,
                      case .record(let base)=member.base,case .record(let server)=member.theirs,
                      case .integer(let prior)?=base.fields["value"],
                      case .integer(let local)?=member.ours.fields["value"],
                      case .integer(let remote)?=server.fields["value"],
                      prior+Int64(delta)==local else{return .unresolved}
                var fields=server.fields;fields["value"] = .integer(remote+Int64(delta))
                drafts.append(.init(id:member.id,recordType:member.ours.recordType,fields:fields))
            }
            return .merged(drafts)
        }
    }
    private struct MalformedMerge:ConflictHandler {
        enum Mode:Sendable {case missing,duplicate,foreign}
        let mode:Mode
        func merge(_ context:ConflictContext) throws -> ConflictResolution {
            let first=context.members[0].ours
            switch mode {
            case .missing:return .merged([first])
            case .duplicate:return .merged([first,first])
            case .foreign:
                let id=RecordID(recordName:"not-a-member",zoneName:first.id.zoneName,zoneOwnerName:first.id.zoneOwnerName)
                return .merged([first,.init(id:id,recordType:first.recordType,fields:first.fields)])
            }
        }
    }

    func testDefinitiveCASRejectAfterDispatchAllowsOneWholeGroupRebase()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s),handler=RelativeHandler()
        await fake.seed(row(a,10));await fake.seed(row(b,0))
        let cache=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true,conflictHandler:handler)
        let session=try await cache.activate(expected:s);try await refresh(cache,session,[a,b])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,12),.confirmed(changeTag:"base")),intent(row(b,0),.confirmed(changeTag:"base"))],session:session,
            conflictIntents:[a:.init(data:Data([2]))])
        await fake.setMode(.definiteRejectionOnce)
        let result=try await cache.synchronize(session:session)
        XCTAssertEqual(result.acknowledged,2);XCTAssertEqual(handler.invoked(),1)
        let calls=await fake.log();XCTAssertEqual(calls.count,2);XCTAssertTrue(calls.allSatisfy{$0.count==2})
        let observed=await fake.remote(a);XCTAssertEqual(observed?.fields["value"],.integer(12))
    }

    func testRepeatedDefinitiveCASRejectsAreBoundedAcrossWholeGroup()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
        for id in [a,b]{await fake.seed(row(id,0))}
        let cache=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true,conflictHandler:OursConflictHandler())
        let session=try await cache.activate(expected:s);try await refresh(cache,session,[a,b])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
        await fake.setMode(.definiteRejection)
        let result=try await cache.synchronize(session:session,maxMutations:10)
        XCTAssertEqual(result.conflicts,2)
        let calls=await fake.log();XCTAssertEqual(calls.count,DurableWriteGroup.maximumMergeAttempts+1)
        let singletonCount=await fake.singleCount();XCTAssertEqual(singletonCount,0)
        let second=try await cache.synchronize(session:session);XCTAssertEqual(second.acknowledged,0)
        let after=await fake.log();XCTAssertEqual(after.count,calls.count)
    }

    func testMalformedMergeCannotDispatchAnySubset()async throws {
        for mode in [MalformedMerge.Mode.missing,.duplicate,.foreign] {
            let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s)
            for id in [a,b]{await fake.seed(row(id,0))}
            let cache=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true,conflictHandler:MalformedMerge(mode:mode))
            let session=try await cache.activate(expected:s);try await refresh(cache,session,[a,b])
            _=try await cache.stageAtomicGroup(saving:[intent(row(a,1),.confirmed(changeTag:"base")),intent(row(b,2),.confirmed(changeTag:"base"))],session:session)
            await fake.seed(row(a,9,tag:"newer"))
            let result=try await cache.synchronize(session:session)
            XCTAssertEqual(result.conflicts,2)
            let calls=await fake.log(),singletons=await fake.singleCount()
            XCTAssertTrue(calls.isEmpty);XCTAssertEqual(singletons,0)
        }
    }

    func testDependentRelativeOperationsRebaseAcrossChangedPredecessor()async throws {
        let s=try scope(),a=id("value",s),b=id("peer1",s),c=id("peer2",s),fake=GroupFixture(s),handler=RelativeHandler()
        await fake.seed(row(a,10));await fake.seed(row(b,0));await fake.seed(row(c,0))
        let cache=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true,conflictHandler:handler)
        let session=try await cache.activate(expected:s);try await refresh(cache,session,[a,b,c])
        let first=try await cache.stageAtomicGroup(saving:[intent(row(a,12),.confirmed(changeTag:"base")),intent(row(b,0),.confirmed(changeTag:"base"))],session:session,
            conflictIntents:[a:.init(data:Data([2]))])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,15),.pending(revision:try XCTUnwrap(first.revisions[a]))),intent(row(c,0),.confirmed(changeTag:"base"))],session:session,
            conflictIntents:[a:.init(data:Data([3]))])
        await fake.seed(row(a,13,tag:"remote"))
        let result=try await cache.synchronize(session:session)
        XCTAssertEqual(result.acknowledged,4);XCTAssertEqual(handler.invoked(),2)
        let calls=await fake.log();XCTAssertEqual(calls.count,2)
        XCTAssertEqual(calls[0].first?.draft.fields["value"],.integer(15))
        XCTAssertEqual(calls[1].first?.draft.fields["value"],.integer(18))
        let final=await fake.remote(a);XCTAssertEqual(final?.fields["value"],.integer(18))
    }

    func testCommittedButLostACKNeverCallsRelativeHandlerOrReplaysDelta()async throws {
        let s=try scope(),a=id("a",s),b=id("b",s),fake=GroupFixture(s),handler=RelativeHandler()
        await fake.seed(row(a,10));await fake.seed(row(b,0))
        let cache=try CloudKitStash(fileURL:path(),backend:fake,writeMode:.enabled,exclusiveOwner:true,conflictHandler:handler)
        let session=try await cache.activate(expected:s);try await refresh(cache,session,[a,b])
        _=try await cache.stageAtomicGroup(saving:[intent(row(a,12),.confirmed(changeTag:"base")),intent(row(b,0),.confirmed(changeTag:"base"))],session:session,
            conflictIntents:[a:.init(data:Data([2]))])
        await fake.setMode(.commitThenLoseReply)
        let first=try await cache.synchronize(session:session)
        XCTAssertEqual(first.outcome,.deferred)
        await fake.setMode(.normal)
        let second=try await cache.synchronize(session:session)
        XCTAssertEqual(second.conflicts,2);XCTAssertEqual(handler.invoked(),0)
        let calls=await fake.log(),final=await fake.remote(a)
        XCTAssertEqual(calls.count,1);XCTAssertEqual(final?.fields["value"],.integer(12))
    }

}
