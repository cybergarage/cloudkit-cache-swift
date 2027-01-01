// SPDX-License-Identifier: Apache-2.0
import CloudKit
import CloudKitStash
import Foundation

/// Fixed synthetic labels and values. No record type/field/zone identifiers
/// beyond the already validated caller-supplied schema configuration.
struct GroupedProbeFixture {
    static let initialValues:[String:Int64] = ["a":1,"b":2,"c":3,"d":4,"e":5]
    static let finalValues:[String:Int64] = ["a":41,"b":12,"c":13,"d":44,"e":5]
    struct RequestValue {
        let draft:RecordDraft
        let base:SaveBase
    }
    static func validateRequests(_ requests:[RecordSaveRequest],config:ProbeConfiguration,zone:CKRecordZone.ID,
                                 original:[String:Int64],desired:[String:Int64]) throws {
        try validateRequestValues(requests.map{.init(draft:$0.draft,base:$0.base)},config:config,zone:zone,original:original,desired:desired)
    }
    static func validateRequestValues(_ requests:[RequestValue],config:ProbeConfiguration,zone:CKRecordZone.ID,
                                      original:[String:Int64],desired:[String:Int64]) throws {
        try require(config.effectiveTrialMode == .groupedWriteBack && zone.zoneName == config.zoneName && zone.ownerName == CKCurrentUserDefaultName,
                    .groupedUnexpectedDispatch)
        try require(original.count == 2 && Set(original.keys)==Set(desired.keys) && Set(original.keys).isSubset(of:Set(initialValues.keys)) && requests.count==2,.groupedUnexpectedDispatch)
        let ids=Set(desired.keys.map{ CKRecord.ID(recordName:"synthetic-"+$0,zoneID:zone) })
        try require(Set(requests.map(\.draft.id.cloudKitID))==ids,.groupedUnexpectedDispatch)
        for request in requests {
            let name=request.draft.id.recordName,label=String(name.dropFirst("synthetic-".count))
            guard let before=original[label],let after=desired[label],case .existing(let base)=request.base else {throw ProbeFailure.groupedUnexpectedDispatch}
            let draft=request.draft
            try require(draft.recordType==config.recordType && base.recordType==config.recordType && base.id==draft.id && base.changeTag != nil && base.systemFields != nil,.groupedUnexpectedDispatch)
            try require(Set(draft.fields.keys)==config.fixtureFieldNames && Set(base.fields.keys)==config.fixtureFieldNames &&
                        draft.fields[config.numberField] == .integer(after) && base.fields[config.numberField] == .integer(before) &&
                        draft.fields[config.textField] == .string(name) && base.fields[config.textField] == .string(name),.groupedUnexpectedDispatch)
            if let field=config.sortDateField,let date=config.fixtureDate(recordName:name) {
                try require(draft.fields[field] == .date(date) && base.fields[field] == .date(date),.groupedUnexpectedDispatch)
            }
        }
    }
}

private actor GroupDispatchTrace {
    private var attempts=0
    private(set) var rejection:[RecordID:GroupMemberFailure]?
    private(set) var committed=false
    func begin() throws {attempts += 1;try require(attempts==1,.groupedUnexpectedDispatch)}
    func rejected(_ causes:[RecordID:GroupMemberFailure]) {rejection=causes}
    func acknowledgedAndDropped() {committed=true}
    func count()->Int {attempts}
}

/// Observe the genuine SDK stale shape before the library's default typed
/// commitGroup adapter classifies it. This excludes an unrelated top-level
/// error being mistaken for the intentionally induced stale record conflict.
private struct ObservedStaleNativeTransport: CloudAtomicWriteBackend {
    let context:ProbeContext
    let native:NativeCloudKitWriteBackend
    func verifiedScope()async throws->CacheScope {try await native.verifiedScope()}
    func fetchRecord(id:RecordID,scope:CacheScope)async throws->BackendRecord {try await native.fetchRecord(id:id,scope:scope)}
    func supportsAtomicWrites(scope:CacheScope)async throws->Bool {try await native.supportsAtomicWrites(scope:scope)}
    func validatePrepared(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope)throws {try native.validatePrepared(saving:saving,deleting:deleting,scope:scope)}
    func saveRecord(_ request:RecordSaveRequest,scope:CacheScope)async throws->ConfirmedRecord {throw ProbeFailure.groupedUnexpectedDispatch}
    func modifyRecords(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope)async throws->NativeRecordModificationResult {
        try require(scope==context.scope && deleting.isEmpty,.groupedUnexpectedDispatch)
        try GroupedProbeFixture.validateRequests(saving,config:context.configuration,zone:context.zone,original:["a":1,"e":5],desired:["a":1,"e":55])
        do {
            let response=try await native.modifyRecords(saving:saving,deleting:[],scope:scope)
            try AtomicCASRejection.validate(saveResults:response.saveResults,deleteResults:response.deleteResults,stale:context.id("a"),other:context.id("e"))
            return response
        } catch let error as CKError {
            try AtomicCASRejection.validate(thrown:error,stale:context.id("a"),other:context.id("e"));throw error
        }
    }
}

/// Deliberately scoped fault-injection adapter: exactly one known group is
/// forwarded through the actual native commitGroup implementation. It does
/// not simulate native success, construct fake tags, split or replay.
private struct GroupedFaultBackend: CloudAtomicWriteBackend {
    enum Scenario: Sendable {case conflict,dropAcknowledgement}
    let context:ProbeContext
    let native:NativeCloudKitWriteBackend
    let scenario:Scenario
    let trace:GroupDispatchTrace
    func verifiedScope() async throws -> CacheScope {try await native.verifiedScope()}
    func fetchRecord(id:RecordID,scope:CacheScope) async throws -> BackendRecord {
        try require(scope==context.scope,.accountMismatch);try context.checkID(id.cloudKitID)
        return try await native.fetchRecord(id:id,scope:scope)
    }
    func supportsAtomicWrites(scope:CacheScope) async throws -> Bool {try await native.supportsAtomicWrites(scope:scope)}
    func validatePrepared(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope) throws {
        try require(scope==context.scope && deleting.isEmpty,.groupedUnexpectedDispatch)
        try validate(saving);try native.validatePrepared(saving:saving,deleting:deleting,scope:scope)
    }
    func saveRecord(_ request:RecordSaveRequest,scope:CacheScope) async throws -> ConfirmedRecord {throw ProbeFailure.groupedUnexpectedDispatch}
    func modifyRecords(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope) async throws -> NativeRecordModificationResult {throw ProbeFailure.groupedUnexpectedDispatch}
    private func validate(_ saving:[RecordSaveRequest]) throws {
        switch scenario {
        case .conflict:try GroupedProbeFixture.validateRequests(saving,config:context.configuration,zone:context.zone,original:["a":1,"e":5],desired:["a":1,"e":55])
        case .dropAcknowledgement:try GroupedProbeFixture.validateRequests(saving,config:context.configuration,zone:context.zone,original:["a":41,"d":4],desired:["a":41,"d":44])
        }
    }
    func commitGroup(saving:[RecordSaveRequest],scope:CacheScope) async throws -> AtomicGroupCommitResult {
        try require(scope==context.scope,.accountMismatch);try validate(saving);try await context.verify();try await trace.begin()
        switch scenario {
        case .conflict:
            // Change the unchanged fence after the exact group preflight,
            // using one deliberate conditional native save to the same row.
            let competitor=try await context.read(context.id("a"));try context.verifyRecord(competitor,id:context.id("a"),value:1)
            context.set(41,on:competitor)
            let changed=try await context.nativeSave(competitor);try context.verifyRecord(changed,id:context.id("a"),value:41)
            let observed=ObservedStaleNativeTransport(context:context,native:native)
            let response=try await observed.commitGroup(saving:saving,scope:scope)
            guard case .rejected(let causes)=response else {throw ProbeFailure.wrongAtomicOutcome}
            let stale=RecordID(context.id("a")),peer=RecordID(context.id("e"))
            // Direct top-level stale failure has no attributable ID. Partial
            // native evidence must identify the stale fixture and no other ID.
            if !causes.isEmpty {
                try require(causes[stale] == .conflict(.conditionalSaveRejected) && Set(causes.keys).isSubset(of:[stale,peer]),.wrongAtomicOutcome)
                if let other=causes[peer] {try require(other == .abortedPeer,.wrongAtomicOutcome)}
            }
            await trace.rejected(causes);return response
        case .dropAcknowledgement:
            let response=try await native.commitGroup(saving:saving,scope:scope)
            guard case .committed(let records)=response,records.count==2 else {throw ProbeFailure.wrongAtomicOutcome}
            // Native adapter has verified actual complete/advanced metadata;
            // independently check exact intended fields here, then deliberately
            // lose the real success response before the local coordinator ACKs.
            let ids=Set(records.map(\.snapshot.id.cloudKitID))
            try require(ids==Set([context.id("a"),context.id("d")]),.wrongAtomicOutcome)
            for record in records {
                let snap=record.snapshot,expected:Int64=snap.id.cloudKitID==context.id("a") ? 41 : 44
                try require(record.completeness == .complete && snap.changeTag != nil && snap.systemFields != nil && snap.fields[context.configuration.numberField] == .integer(expected),.wrongAtomicOutcome)
            }
            await trace.acknowledgedAndDropped()
            throw ProbeFailure.intentionalLostAcknowledgement
        }
    }
}

struct GroupedDevelopmentProbe {
    struct QueueProof:Sendable {
        let first:LocalAtomicGroupReceipt
        let second:LocalAtomicGroupReceipt
        let tags:[String:String]
    }
    struct LostProof:Sendable {
        let first:LocalAtomicGroupReceipt
        let second:LocalAtomicGroupReceipt
        let tags:[String:String]
        fileprivate let trace:GroupDispatchTrace
    }
    private static func tags(_ c:ProbeContext,values:[String:Int64]) async throws -> [String:String] {
        var result:[String:String]=[:]
        for (label,value) in values {
            let item=try await c.read(c.id(label));try c.verifyRecord(item,id:c.id(label),value:value)
            guard let tag=item.recordChangeTag else {throw ProbeFailure.unexpectedResult};result[label]=tag
        }
        return result
    }
    private static func sameReceipt(_ a:LocalAtomicGroupReceipt,_ b:LocalAtomicGroupReceipt)throws {
        try require(a.groupID==b.groupID && a.memberRevisions==b.memberRevisions)
    }
    private static func local(_ db:CloudKitStashDatabase,_ c:ProbeContext,_ label:String,_ value:Int64)async throws -> CKRecord {
        let record=try await db.record(for:c.id(label))
        try require(record.recordID==c.id(label) && record.recordType==c.configuration.recordType && record.recordChangeTag==nil && c.count(record)==value && Set(record.allKeys())==c.configuration.fixtureFieldNames)
        return record
    }
    private static func receipt(_ db:CloudKitStashDatabase,_ record:CKRecord)async throws -> LocalAtomicGroupReceipt {
        guard let result=try await db.pendingAtomicGroup(for:record) else {throw ProbeFailure.unexpectedResult};return result
    }
    private static func rejectOldReceipt(_ db:CloudKitStashDatabase,_ receipt:LocalAtomicGroupReceipt)async throws {
        do {_ = try await db.syncStatus(for:receipt);throw ProbeFailure.unexpectedResult}
        catch let error as CacheError where error == .invalidScope {}
    }
    static func fullBatch(_ c:ProbeContext,file:URL)async throws {
        let db=try await c.makeDatabase(file:file,readPolicy:.remoteConfirmed,writePolicy:.writeThrough)
        let result=try await db.records(for:["a","b","c","d","e"].map(c.id),desiredKeys:nil)
        try require(Set(result.keys)==Set(GroupedProbeFixture.initialValues.keys.map(c.id)))
        for (label,value) in GroupedProbeFixture.initialValues {
            guard let record=try result[c.id(label)]?.get() else {throw ProbeFailure.unexpectedResult}
            try c.verifyRecord(record,id:c.id(label),value:value)
            let clone=try await db.editableCopy(of:record)
            try c.verifyRecord(clone,id:record.recordID,value:value)
            try require(clone !== record && clone.recordChangeTag==record.recordChangeTag)
        }
        try require((try await db.syncStatus()).pendingRecords==0)
        await db.deactivate()
    }
    static func queue(_ c:ProbeContext,file:URL)async throws -> QueueProof {
        let original=try await tags(c,values:GroupedProbeFixture.initialValues)
        let db=try await c.makeGroupedDatabase(file:file)
        for label in ["a","b","c"] {_=try await db.refreshRecord(for:c.id(label))}
        let a=try await local(db,c,"a",1),b=try await db.editableCopy(of:local(db,c,"b",2))
        c.set(12,on:b)
        let first=try await db.modifyRecords(saving:[a,b],deleting:[],savePolicy:.ifServerRecordUnchanged,atomically:true)
        try require(Set(first.saveResults.keys)==Set([c.id("a"),c.id("b")]) && first.deleteResults.isEmpty)
        guard let savedB=try first.saveResults[c.id("b")]?.get(),let savedA=try first.saveResults[c.id("a")]?.get() else {throw ProbeFailure.unexpectedResult}
        try require(savedA.recordChangeTag==nil && savedB.recordChangeTag==nil && c.count(savedA)==1 && c.count(savedB)==12)
        let firstReceipt=try await receipt(db,savedB)
        let parent=try await local(db,c,"a",1),child=try await local(db,c,"c",3);c.set(13,on:child)
        let second=try await db.saveAtomicGroup([parent,child])
        try require(firstReceipt.groupID != second.receipt.groupID && firstReceipt.memberRevisions[RecordID(c.id("a"))] != second.receipt.memberRevisions[RecordID(c.id("a"))])
        try require(try await db.syncStatus(for:firstReceipt) == .pending(state:.queued,memberFailures:[:]))
        try require(try await db.syncStatus(for:second.receipt) == .pending(state:.queued,memberFailures:[:]))
        try require((try await db.syncStatus()).pendingRecords==3)
        try require((try await tags(c,values:GroupedProbeFixture.initialValues))==original)
        await db.deactivate()
        return .init(first:firstReceipt,second:second.receipt,tags:original)
    }
    static func resume(_ c:ProbeContext,file:URL,proof:QueueProof)async throws {
        let db=try await c.makeGroupedDatabase(file:file)
        try await rejectOldReceipt(db,proof.first)
        let first=try await receipt(db,local(db,c,"b",12)),second=try await receipt(db,local(db,c,"c",13))
        try sameReceipt(first,proof.first);try sameReceipt(second,proof.second)
        try require((try await tags(c,values:GroupedProbeFixture.initialValues))==proof.tags)
        let firstSync=try await db.synchronize(maxMutations:1)
        try require(firstSync.acknowledged==2 && firstSync.outcome == .morePending)
        try require(try await db.syncStatus(for:first) == .notPending)
        try require(try await db.syncStatus(for:second) == .pending(state:.queued,memberFailures:[:]))
        let afterFirst=try await tags(c,values:["a":1,"b":12,"c":3,"d":4,"e":5])
        try require(afterFirst["a"] != proof.tags["a"] && afterFirst["b"] != proof.tags["b"] && afterFirst["c"]==proof.tags["c"] && afterFirst["d"]==proof.tags["d"] && afterFirst["e"]==proof.tags["e"])
        let secondSync=try await db.synchronize(maxMutations:1)
        try require(secondSync.acknowledged==2 && secondSync.outcome == .complete)
        try require((try await db.syncStatus()).pendingRecords==0)
        try require(try await db.syncStatus(for:second) == .notPending)
        let afterSecond=try await tags(c,values:["a":1,"b":12,"c":13,"d":4,"e":5])
        try require(afterSecond["a"] != afterFirst["a"] && afterSecond["c"] != afterFirst["c"] && afterSecond["b"]==afterFirst["b"] && afterSecond["d"]==afterFirst["d"] && afterSecond["e"]==afterFirst["e"])
        await db.deactivate()
    }
    static func staleCAS(_ c:ProbeContext,file:URL)async throws {
        let before=try await tags(c,values:["a":1,"b":12,"c":13,"d":4,"e":5])
        let trace=GroupDispatchTrace(),backend=GroupedFaultBackend(context:c,native:c.writer,scenario:.conflict,trace:trace)
        let db=try await c.makeGroupedDatabase(file:file,backend:backend)
        let a=try await db.refreshRecord(for:c.id("a")),e=try await db.refreshRecord(for:c.id("e"));c.set(55,on:e)
        let accepted=try await db.saveAtomicGroup([a,e])
        let sync=try await db.synchronize()
        guard let causes=await trace.rejection else {throw ProbeFailure.wrongAtomicOutcome}
        try require(sync.outcome == .conflicts && sync.acknowledged==0)
        try require(await trace.count()==1)
        try require(try await db.syncStatus(for:accepted.receipt) == .pending(state:.conflict(.conditionalSaveRejected),memberFailures:causes))
        let observed=try await tags(c,values:["a":41,"b":12,"c":13,"d":4,"e":5])
        try require(observed["a"] != before["a"] && observed["e"]==before["e"] && observed["b"]==before["b"] && observed["c"]==before["c"] && observed["d"]==before["d"])
        // Caller-approved synthetic local resolution only. No cloud delete/undo.
        try await db.discardAtomicGroup(accepted.receipt)
        try require(try await db.syncStatus(for:accepted.receipt) == .notPending)
        try require((try await db.syncStatus()).pendingRecords==0)
        try require((try await tags(c,values:["a":41,"b":12,"c":13,"d":4,"e":5]))==observed)
        await db.deactivate()
    }
    static func dropAck(_ c:ProbeContext,file:URL)async throws -> LostProof {
        let before=try await tags(c,values:["a":41,"b":12,"c":13,"d":4,"e":5])
        let trace=GroupDispatchTrace(),backend=GroupedFaultBackend(context:c,native:c.writer,scenario:.dropAcknowledgement,trace:trace)
        let db=try await c.makeGroupedDatabase(file:file,backend:backend)
        let a=try await db.refreshRecord(for:c.id("a")),d=try await db.refreshRecord(for:c.id("d"));c.set(44,on:d)
        let first=try await db.saveAtomicGroup([a,d])
        let parent=try await local(db,c,"a",41),e=try await db.refreshRecord(for:c.id("e"));c.set(55,on:e)
        let second=try await db.saveAtomicGroup([parent,e])
        let result=try await db.synchronize()
        try require(result.outcome == .deferred && result.acknowledged==0)
        try require(await trace.committed);try require(await trace.count()==1)
        try require(try await db.syncStatus(for:first.receipt) == .pending(state:.reconciling,memberFailures:[:]))
        try require(try await db.syncStatus(for:second.receipt) == .pending(state:.reconciling,memberFailures:[:]))
        do {try await db.discardAtomicGroup(first.receipt);throw ProbeFailure.unexpectedResult}
        catch let error as CacheError where error == .pendingWork {}
        let after=try await tags(c,values:GroupedProbeFixture.finalValues)
        try require(after["a"] != before["a"] && after["d"] != before["d"] && after["e"]==before["e"] && after["b"]==before["b"] && after["c"]==before["c"])
        await db.deactivate()
        return .init(first:first.receipt,second:second.receipt,tags:after,trace:trace)
    }
    static func resumeDropped(_ c:ProbeContext,file:URL,proof:LostProof)async throws {
        let backend=GroupedFaultBackend(context:c,native:c.writer,scenario:.dropAcknowledgement,trace:proof.trace)
        let db=try await c.makeGroupedDatabase(file:file,backend:backend)
        try await rejectOldReceipt(db,proof.first)
        let first=try await receipt(db,local(db,c,"d",44)),second=try await receipt(db,local(db,c,"e",55))
        try sameReceipt(first,proof.first);try sameReceipt(second,proof.second)
        let result=try await db.synchronize()
        try require(result.outcome == .conflicts && result.acknowledged==0)
        try require(await proof.trace.count()==1)
        guard case .pending(.conflict(.ambiguousGroupOutcome),let causes)=try await db.syncStatus(for:first) else {throw ProbeFailure.wrongAtomicOutcome}
        try require(causes[RecordID(c.id("a"))] == .conflict(.serverChanged) && causes[RecordID(c.id("d"))] == .conflict(.serverChanged))
        try require(try await db.syncStatus(for:second) == .pending(state:.conflict(.ambiguousGroupOutcome),memberFailures:[:]))
        try require((try await tags(c,values:GroupedProbeFixture.finalValues))==proof.tags)
        do {try await db.discardAtomicGroup(first);throw ProbeFailure.unexpectedResult}
        catch let error as CacheError where error == .pendingWork {}
        try await db.discardAtomicGroup(second);try await db.discardAtomicGroup(first)
        try require(try await db.syncStatus(for:first) == .notPending)
        try require(try await db.syncStatus(for:second) == .notPending)
        try require((try await db.syncStatus()).pendingRecords==0)
        try require((try await tags(c,values:GroupedProbeFixture.finalValues))==proof.tags)
        try require(await proof.trace.count()==1)
        await db.deactivate()
    }
}
