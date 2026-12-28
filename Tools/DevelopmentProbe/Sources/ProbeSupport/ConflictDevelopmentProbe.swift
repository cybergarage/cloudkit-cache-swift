// SPDX-License-Identifier: Apache-2.0
import CloudKit
import CloudKitCache
import Foundation

/// Generic integer operation fixture. The cache cannot interpret its metadata.
/// No product-specific record types, field names, or account identifiers.
final class ProbeRelativeHandler: ConflictHandler, @unchecked Sendable {
    let numberField:String
    private let lock=NSLock()
    private var calls=0
    init(numberField:String){self.numberField=numberField}
    func count()->Int {lock.lock();defer{lock.unlock()};return calls}
    func merge(_ context:ConflictContext)throws->ConflictResolution {
        lock.lock();calls+=1;lock.unlock()
        guard context.members.count==2 else{return .unresolved}
        var drafts:[RecordDraft]=[]
        for member in context.members {
            guard let operation=member.intent else {
                guard member.base == member.theirs,case .record(let server)=member.theirs,
                      server==member.ours else{return .unresolved}
                drafts.append(server);continue
            }
            guard operation.data.count==1,let amount=operation.data.first,
                  (1...3).contains(amount),case .integer(let local)?=member.ours.fields[numberField]
            else{return .unresolved}
            let delta=Int64(amount)
            let baseValue:Int64
            switch member.base {
            case .record(let base):guard case .integer(let n)?=base.fields[numberField] else{return .unresolved};baseValue=n
            case .unknown,.absent:baseValue=0
            }
            guard baseValue.addingReportingOverflow(delta).overflow==false,baseValue+delta==local else{return .unresolved}
            let current:RecordDraft
            let remote:Int64
            switch member.theirs {
            case .record(let row):
                current=row;guard case .integer(let n)?=row.fields[numberField] else{return .unresolved};remote=n
            case .absent:
                guard member.base == .unknown || member.base == .absent else{return .unresolved}
                current=member.ours;remote=0
            case .unknown:return .unresolved
            }
            let sum=remote.addingReportingOverflow(delta)
            guard !sum.overflow else{return .unresolved}
            var fields=current.fields;fields[numberField] = .integer(sum.partialValue)
            drafts.append(.init(id:member.id,recordType:member.ours.recordType,fields:fields))
        }
        return .merged(drafts)
    }
}

private actor ConflictDispatchTrace {
    var count=0
    var rejected=false
    var committed=false
    func next(max:Int)throws->Int {count+=1;try require(count<=max,.groupedUnexpectedDispatch);return count}
    func markRejected(){rejected=true}
    func markCommitted(){committed=true}
    func proof()->(Int,Bool,Bool){(count,rejected,committed)}
}

/// One actual native competitor edit after exact preflight; one known
/// rejection and one rebased request. Lost-ACK mode forwards one genuine
/// native commit only, then throws without manufacturing any response.
private struct ConflictProbeTransport:CloudAtomicWriteBackend {
    enum Mode:Sendable {case stale,loseACK}
    let c:ProbeContext
    let mode:Mode
    let trace:ConflictDispatchTrace
    var native:NativeCloudKitWriteBackend {c.writer}
    func verifiedScope()async throws->CacheScope {try await native.verifiedScope()}
    func fetchRecord(id:RecordID,scope:CacheScope)async throws->BackendRecord {
        try require(scope==c.scope,.accountMismatch);try c.checkID(id.cloudKitID)
        return try await native.fetchRecord(id:id,scope:scope)
    }
    func supportsAtomicWrites(scope:CacheScope)async throws->Bool {try await native.supportsAtomicWrites(scope:scope)}
    func saveRecord(_ request:RecordSaveRequest,scope:CacheScope)async throws->ConfirmedRecord {throw ProbeFailure.groupedUnexpectedDispatch}
    func modifyRecords(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope)async throws->NativeRecordModificationResult {throw ProbeFailure.groupedUnexpectedDispatch}
    func validatePrepared(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope)throws {
        try require(scope==c.scope && deleting.isEmpty,.groupedUnexpectedDispatch)
        try validate(saving)
        try native.validatePrepared(saving:saving,deleting:deleting,scope:scope)
    }
    private func validate(_ saving:[RecordSaveRequest])throws {
        try require(c.configuration.effectiveTrialMode == .conflictHandlers && saving.count==2 &&
                    Set(saving.map(\.draft.id.cloudKitID))==Set([c.id("a"),c.id("b")]),.groupedUnexpectedDispatch)
        for req in saving {
            let draft=req.draft
            try c.checkID(draft.id.cloudKitID)
            guard case .existing(let base)=req.base else{throw ProbeFailure.groupedUnexpectedDispatch}
            try require(base.id==draft.id && base.changeTag != nil && base.systemFields != nil &&
                        draft.recordType==c.configuration.recordType && base.recordType==draft.recordType &&
                        Set(draft.fields.keys)==c.configuration.fixtureFieldNames && Set(base.fields.keys)==c.configuration.fixtureFieldNames &&
                        draft.fields[c.configuration.textField] == .string(draft.id.recordName) &&
                        base.fields[c.configuration.textField] == .string(draft.id.recordName),.groupedUnexpectedDispatch)
            if let field=c.configuration.sortDateField,let date=c.configuration.fixtureDate(recordName:draft.id.recordName) {
                try require(draft.fields[field] == .date(date) && base.fields[field] == .date(date),.groupedUnexpectedDispatch)
            }
            if draft.id.cloudKitID==c.id("b") {
                try require(draft.fields[c.configuration.numberField] == .integer(2) && base.fields[c.configuration.numberField] == .integer(2),.groupedUnexpectedDispatch)
            } else {
                let pair=(base.fields[c.configuration.numberField],draft.fields[c.configuration.numberField])
                switch mode {
                case .stale:try require((pair.0 == .integer(15) && pair.1 == .integer(17)) || (pair.0 == .integer(18) && pair.1 == .integer(20)),.groupedUnexpectedDispatch)
                case .loseACK:try require(pair.0 == .integer(20) && pair.1 == .integer(22),.groupedUnexpectedDispatch)
                }
            }
        }
    }
    func commitGroup(saving:[RecordSaveRequest],scope:CacheScope)async throws->AtomicGroupCommitResult {
        try validate(saving);try require(scope==c.scope,.accountMismatch);try await c.verify()
        let attempt=try await trace.next(max:mode == .stale ? 2 : 1)
        if mode == .stale && attempt==1 {
            let peer=try await c.read(c.id("a"));try c.verifyRecord(peer,id:c.id("a"),value:15)
            let beforeFence=try await c.read(c.id("b"));try c.verifyRecord(beforeFence,id:c.id("b"),value:2)
            c.set(18,on:peer);try c.verifyRecord(try await c.nativeSave(peer),id:c.id("a"),value:18)
            let response=try await native.commitGroup(saving:saving,scope:scope)
            guard case .rejected=response else {throw ProbeFailure.wrongAtomicOutcome}
            let afterFence=try await c.read(c.id("b"))
            try c.verifyRecord(afterFence,id:c.id("b"),value:2)
            try require(afterFence.recordChangeTag==beforeFence.recordChangeTag,.wrongAtomicOutcome)
            try c.verifyRecord(try await c.read(c.id("a")),id:c.id("a"),value:18)
            await trace.markRejected();return response
        }
        let response=try await native.commitGroup(saving:saving,scope:scope)
        guard case .committed(let rows)=response,rows.count==2 else{throw ProbeFailure.wrongAtomicOutcome}
        await trace.markCommitted()
        if mode == .loseACK {throw ProbeFailure.intentionalLostAcknowledgement}
        return response
    }
}

struct ConflictDevelopmentProbe {
    static let finalValues:[String:Int64]=["a":99,"b":2,"c":18,"e":5]
    // Only exact possible synthetic stage values qualify for failure cleanup.
    static let allowedFailureValues:[String:Set<Int64>]=["a":[1,10,12,15,18,20,22,99],"b":[2],"c":[3,10,13,15,18],"d":[4],"e":[2,5]]
    private static func setRemote(_ c:ProbeContext,_ label:String,from:Int64,to:Int64)async throws {
        let row=try await c.read(c.id(label));try c.verifyRecord(row,id:c.id(label),value:from)
        c.set(to,on:row);try c.verifyRecord(try await c.nativeSave(row),id:c.id(label),value:to)
    }
    private static func confirm(_ c:ProbeContext,_ label:String,_ value:Int64)async throws {
        try c.verifyRecord(try await c.read(c.id(label)),id:c.id(label),value:value)
    }
    private static func remove(_ c:ProbeContext,_ label:String)async throws {
        let result=try await c.nativeModify(saving:[],deleting:[c.id(label)])
        guard let outcome=result.deleteResults[c.id(label)] else{throw ProbeFailure.unexpectedResult}
        _=try outcome.get();try await c.expectMissing(c.id(label))
    }
    private static func stage(_ db:CloudKitCacheDatabase,_ c:ProbeContext,value:String,fence:String,
                              absolute:Int64,delta:UInt8?,unknown:Bool=false,refresh:Bool=true)async throws->LocalAtomicGroupAcceptance {
        let item:CKRecord
        if unknown {item=try c.configuration.seedRecord(label:value,zone:c.zone)}
        else if refresh {item=try await db.refreshRecord(for:c.id(value))}
        else {item=try await db.record(for:c.id(value))}
        let peer:CKRecord
        if refresh {peer=try await db.refreshRecord(for:c.id(fence))}
        else {peer=try await db.record(for:c.id(fence))}
        c.set(absolute,on:item)
        let intents=delta.map{[item.recordID:ConflictIntent(data:Data([$0]))]} ?? [:]
        return try await db.saveAtomicGroup([item,peer],intents:intents,unverifiedCreationIDs:unknown ? [item.recordID] : [])
    }
    static func run(_ c:ProbeContext,scratch:URL)async throws {
        try require(c.configuration.effectiveTrialMode == .conflictHandlers,.groupedUnexpectedDispatch)
        let handler=ProbeRelativeHandler(numberField:c.configuration.numberField)
        func file(_ name:String)->URL {scratch.appendingPathComponent(name+".sqlite")}
        try await setRemote(c,"a",from:1,to:10)
        let first=try await c.makeGroupedDatabase(file:file("first"),conflictHandler:handler)
        _=try await stage(first,c,value:"a",fence:"b",absolute:12,delta:2)
        let queued:LocalAtomicGroupAcceptance
        do {
            let second=try await c.makeGroupedDatabase(file:file("second"),conflictHandler:handler)
            queued=try await stage(second,c,value:"a",fence:"b",absolute:13,delta:3)
            await second.deactivate()
        }
        try require(try await first.synchronize().acknowledged==2);await first.deactivate()
        let reopened=try await c.makeGroupedDatabase(file:file("second"),conflictHandler:handler)
        let pending=try await reopened.record(for:c.id("a"))
        let restored=try await reopened.pendingAtomicGroup(for:pending)
        try require(restored?.groupID==queued.receipt.groupID && restored?.memberRevisions==queued.receipt.memberRevisions)
        try require(try await reopened.synchronize().acknowledged==2)
        await reopened.deactivate();try await confirm(c,"a",15)
        print("PASS native relative competing clients and durable reopen")

        try await remove(c,"e")
        let u1=try await c.makeGroupedDatabase(file:file("unknown1"),conflictHandler:handler)
        _=try await stage(u1,c,value:"e",fence:"b",absolute:2,delta:2,unknown:true)
        let unknownReceipt:LocalAtomicGroupAcceptance
        do {
            let u2=try await c.makeGroupedDatabase(file:file("unknown2"),conflictHandler:handler)
            unknownReceipt=try await stage(u2,c,value:"e",fence:"b",absolute:3,delta:3,unknown:true)
            await u2.deactivate()
        }
        try require(try await u1.synchronize().acknowledged==2);await u1.deactivate()
        let u2=try await c.makeGroupedDatabase(file:file("unknown2"),conflictHandler:handler)
        let unknownPending=try await u2.record(for:c.id("e"))
        let unknownRestored=try await u2.pendingAtomicGroup(for:unknownPending)
        try require(unknownRestored?.memberRevisions==unknownReceipt.receipt.memberRevisions)
        try require(try await u2.synchronize().acknowledged==2);await u2.deactivate()
        try await confirm(c,"e",5)
        print("PASS native explicit unknown creation merge")

        try await setRemote(c,"c",from:3,to:10)
        let dependent=try await c.makeGroupedDatabase(file:file("dependent"),conflictHandler:handler)
        _=try await stage(dependent,c,value:"c",fence:"d",absolute:12,delta:2)
        _=try await stage(dependent,c,value:"c",fence:"d",absolute:15,delta:3,refresh:false)
        try await setRemote(c,"c",from:10,to:13)
        try require(try await dependent.synchronize().acknowledged==4);await dependent.deactivate()
        try await confirm(c,"c",18)
        print("PASS native dependent relative operations")

        let staleTrace=ConflictDispatchTrace()
        let stale=try await c.makeGroupedDatabase(file:file("stale"),backend:ConflictProbeTransport(c:c,mode:.stale,trace:staleTrace),conflictHandler:handler)
        _=try await stage(stale,c,value:"a",fence:"b",absolute:17,delta:2)
        let staleResult=try await stale.synchronize()
        let staleProof=await staleTrace.proof()
        try require(staleResult.acknowledged==2 && staleProof.0==2 && staleProof.1 && staleProof.2,.wrongAtomicOutcome)
        await stale.deactivate();try await confirm(c,"a",20)
        print("PASS native CAS rejection and exact whole-group rebase")

        let lostTrace=ConflictDispatchTrace(),before=handler.count()
        do {
            let lost=try await c.makeGroupedDatabase(file:file("lost"),backend:ConflictProbeTransport(c:c,mode:.loseACK,trace:lostTrace),conflictHandler:handler)
            _=try await stage(lost,c,value:"a",fence:"b",absolute:22,delta:2)
            let uncertain=try await lost.synchronize()
            try require(uncertain.outcome == .deferred && uncertain.acknowledged==0)
            await lost.deactivate()
        }
        let again=try await c.makeGroupedDatabase(file:file("lost"),backend:ConflictProbeTransport(c:c,mode:.loseACK,trace:lostTrace),conflictHandler:handler)
        let reconciled=try await again.synchronize(),lostProof=await lostTrace.proof()
        try require(reconciled.outcome == .conflicts && reconciled.acknowledged==0 && lostProof.0==1 && lostProof.2 && handler.count()==before)
        await again.deactivate();try await confirm(c,"a",22)
        print("PASS actual committed-but-lost ACK retained, no merge/replay")

        let absolute=try await c.makeGroupedDatabase(file:file("absolute"),conflictHandler:TheirsConflictHandler())
        _=try await stage(absolute,c,value:"a",fence:"b",absolute:77,delta:nil)
        try await setRemote(c,"a",from:22,to:99)
        let adopted=try await absolute.synchronize()
        try require(adopted.acknowledged==0 && adopted.conflicts==0)
        try require(c.count(try await absolute.record(for:c.id("a")))==99)
        await absolute.deactivate()
        let deletion=try await c.makeGroupedDatabase(file:file("delete"),conflictHandler:TheirsConflictHandler())
        _=try await stage(deletion,c,value:"c",fence:"d",absolute:77,delta:nil)
        let relative=try await c.makeGroupedDatabase(file:file("deleted-fence"),conflictHandler:handler)
        _=try await stage(relative,c,value:"c",fence:"d",absolute:20,delta:2)
        try await remove(c,"d")
        let refused=try await relative.synchronize()
        try require(refused.outcome == .conflicts && refused.acknowledged==0 && refused.conflicts==2)
        try await c.expectMissing(c.id("d"));try await confirm(c,"c",18)
        await relative.deactivate()
        let deleted=try await deletion.synchronize()
        try require(deleted.acknowledged==0 && deleted.conflicts==0)
        try await c.expectMissing(c.id("d"));try await confirm(c,"c",18)
        await deletion.deactivate()
        print("PASS server choice absolute conflict and missing peer, no resurrection")
    }
}
