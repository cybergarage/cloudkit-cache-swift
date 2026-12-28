// SPDX-License-Identifier: Apache-2.0
import CloudKit
import CloudKitCache
import Foundation

func require(_ condition: Bool, _ failure: ProbeFailure = .unexpectedResult) throws {
    guard condition else { throw failure }
}

struct ProbeContext: Sendable {
    let configuration: ProbeConfiguration
    let container: CKContainer
    let scope: CacheScope
    let zone: CKRecordZone.ID
    var database: CKDatabase { container.privateCloudDatabase }
    var writer: NativeCloudKitWriteBackend {
        .init(container:container,zoneID:zone,verifiedEnvironment:{
            try SignedCloudKitScope.current().requireDevelopment(container:configuration.containerIdentifier)
            return .development
        })
    }
    var reader: NativeCloudKitReadBackend {
        .init(container:container,zoneID:zone,verifiedEnvironment:{
            try SignedCloudKitScope.current().requireDevelopment(container:configuration.containerIdentifier)
            return .development
        })
    }
    static func establish(_ config: ProbeConfiguration) async throws -> Self {
        try config.validate(requireExecution:true)
        // Before constructing a CloudKit container, require actual signed
        // Development entitlement and exact configured container.
        try SignedCloudKitScope.current().requireDevelopment(container:config.containerIdentifier)
        let container = CKContainer(identifier:config.containerIdentifier)
        guard try await container.accountStatus() == .available else { throw ProbeFailure.accountUnavailable }
        let account = try await container.userRecordID()
        try require(digest(account.recordName) == config.accountSHA256,.accountMismatch)
        let zone = CKRecordZone.ID(zoneName:config.zoneName,ownerName:CKCurrentUserDefaultName)
        let scope = try CacheScope(container:config.containerIdentifier,environment:.development,
            accountRecordName:account.recordName,zoneName:zone.zoneName,zoneOwnerName:zone.ownerName)
        let context = Self(configuration:config,container:container,scope:scope,zone:zone)
        try await context.verify()
        return context
    }
    func verify() async throws {
        try SignedCloudKitScope.current().requireDevelopment(container:configuration.containerIdentifier)
        try require(try await reader.verifiedScope() == scope,.accountMismatch)
        try Task.checkCancellation()
    }
    func checked<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        try await verify()
        let value = try await operation()
        try await verify()
        return value
    }
    func id(_ suffix: String) -> CKRecord.ID { .init(recordName:"synthetic-"+suffix,zoneID:zone) }
    func checkID(_ id: CKRecord.ID) throws {
        try require(id.zoneID == zone && ["a","b","c","d","e"].contains(String(id.recordName.dropFirst("synthetic-".count))) &&
                    id.recordName.hasPrefix("synthetic-"))
    }
    func count(_ record: CKRecord) -> Int64? { (record[configuration.numberField] as? NSNumber)?.int64Value }
    func set(_ value: Int64, on record: CKRecord) { record[configuration.numberField] = NSNumber(value:value) }
    func verifyRecord(_ record: CKRecord, id: CKRecord.ID, value: Int64) throws {
        try checkID(id)
        try require(record.recordID == id && record.recordType == configuration.recordType &&
                    count(record) == value && record[configuration.textField] as? String == id.recordName &&
                    record.recordChangeTag != nil && Set(record.allKeys()) == configuration.fixtureFieldNames)
        if let field = configuration.sortDateField {
            try require(record[field] as? Date == configuration.fixtureDate(recordName:id.recordName))
        }
    }
    func read(_ id: CKRecord.ID) async throws -> CKRecord {
        try checkID(id)
        let record = try await checked { try await database.record(for:id) }
        try require(record.recordID == id && record.recordType == configuration.recordType)
        return record
    }
    func expectMissing(_ id: CKRecord.ID) async throws {
        try checkID(id)
        try await verify()
        do { _ = try await database.record(for:id); throw ProbeFailure.unexpectedResult }
        catch let error as CKError where error.code == .unknownItem {}
        try await verify()
    }
    func nativeModify(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> NativeRecordModificationResult {
        for record in saving {
            try checkID(record.recordID)
            try require(record.recordType == configuration.recordType &&
                        Set(record.allKeys()) == configuration.fixtureFieldNames)
            if let field = configuration.sortDateField {
                try require(record[field] as? Date == configuration.fixtureDate(recordName:record.recordID.recordName))
            }
        }
        for id in deleting { try checkID(id) }
        try require(saving.count + deleting.count <= 5)
        let result = try await checked {
            try await database.modifyRecords(saving:saving,deleting:deleting,savePolicy:.ifServerRecordUnchanged,atomically:true)
        }
        try require(Set(result.saveResults.keys) == Set(saving.map(\.recordID)) &&
                    Set(result.deleteResults.keys) == Set(deleting))
        return result
    }
    func nativeSave(_ record: CKRecord) async throws -> CKRecord {
        let result = try await nativeModify(saving:[record],deleting:[])
        guard let saved = result.saveResults[record.recordID] else { throw ProbeFailure.unexpectedResult }
        return try saved.get()
    }
    func makeDatabase(file: URL, readPolicy: CloudKitReadPolicy, writePolicy: CloudKitWritePolicy) async throws -> CloudKitCacheDatabase {
        try await CloudKitCacheDatabase.connect(fileURL:file,container:container,zoneID:zone,
            expectedScope:scope,readPolicy:readPolicy,writePolicy:writePolicy,verifiedEnvironment:{
                try SignedCloudKitScope.current().requireDevelopment(container:configuration.containerIdentifier)
                return .development
            })
    }
    func makeGroupedDatabase(file:URL, backend:(any CloudAtomicWriteBackend)? = nil,
                             conflictHandler:any ConflictHandler = RejectConflictHandler()) async throws -> CloudKitCacheDatabase {
        let selected:any CloudAtomicWriteBackend=backend ?? writer
        let cache=try CloudKitCache(fileURL:file,backend:selected,writeMode:.enabled,exclusiveOwner:true,conflictHandler:conflictHandler)
        return try await CloudKitCacheDatabase.connect(cache:cache,expectedScope:scope,readPolicy:.cacheOnly,
                                                      writePolicy:.writeBack,atomicWriteBackGroups:.enabled)
    }

    func requireZoneMissing() async throws {
        try await verify()
        do { _ = try await database.recordZone(for:zone); throw ProbeFailure.zoneAlreadyExists }
        catch let error as CKError where error.code == .zoneNotFound {}
        try await verify()
    }
    func inventory() async throws -> Set<CKRecord.ID> {
        let result = try await checked {
            try await database.recordZoneChanges(inZoneWith:zone,since:nil,desiredKeys:[],resultsLimit:100)
        }
        try require(!result.moreComing,.unexpectedZoneInventory)
        for (id, modification) in result.modificationResultsByID {
            try checkID(id)
            let record = try modification.get().record
            try require(record.recordID == id && record.recordType == configuration.recordType,.unexpectedZoneInventory)
        }
        for deletion in result.deletions { try checkID(deletion.recordID) }
        return Set(result.modificationResultsByID.keys)
    }
}

/// The only competing mutation during the CAS test is a deliberate, one-time
/// write to the known synthetic "a" row after the library's preflight.
private actor RaceLatch {
    private var used = false
    func take() throws {
        guard !used else { throw ProbeFailure.unexpectedResult }
        used = true
    }
    func consumed() -> Bool { used }
}
private struct CompetingCASBackend: CloudAtomicWriteBackend {
    let context: ProbeContext
    let native: NativeCloudKitWriteBackend
    let latch: RaceLatch
    func verifiedScope() async throws -> CacheScope { try await native.verifiedScope() }
    func fetchRecord(id: RecordID,scope:CacheScope) async throws -> BackendRecord {
        try await native.fetchRecord(id:id,scope:scope)
    }
    func saveRecord(_ request: RecordSaveRequest,scope:CacheScope) async throws -> ConfirmedRecord {
        throw ProbeFailure.unexpectedResult // never split a group
    }
    func supportsAtomicWrites(scope:CacheScope) async throws -> Bool {
        try await native.supportsAtomicWrites(scope:scope)
    }
    func validatePrepared(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope) throws {
        try native.validatePrepared(saving:saving,deleting:deleting,scope:scope)
    }
    func modifyRecords(saving:[RecordSaveRequest],deleting:[RecordID],scope:CacheScope) async throws -> NativeRecordModificationResult {
        try require(scope == context.scope && deleting.isEmpty &&
                    Set(saving.map { $0.draft.id.cloudKitID }) == Set([context.id("a"),context.id("e")]))
        try await latch.take()
        let competing = try await context.read(context.id("a"))
        try context.verifyRecord(competing,id:context.id("a"),value:11)
        context.set(41,on:competing)
        let changed = try await context.nativeSave(competing)
        try context.verifyRecord(changed,id:context.id("a"),value:41)
        // Submit the already prepared stale original group exactly once.
        return try await native.modifyRecords(saving:saving,deleting:deleting,scope:scope)
    }
}

private actor DeltaTrace: ZoneDeltaBackend {
    nonisolated let zoneTokenFormat: String
    let native: NativeCloudKitReadBackend
    private var tokenPresent: [Bool] = []
    init(native:NativeCloudKitReadBackend) { self.native=native; zoneTokenFormat=native.zoneTokenFormat }
    func verifiedScope() async throws -> CacheScope { try await native.verifiedScope() }
    func fetchRecord(id:RecordID,scope:CacheScope) async throws -> BackendRecord {
        try await native.fetchRecord(id:id,scope:scope)
    }
    func fetchZoneChanges(scope:CacheScope,since token:ZoneChangeToken?,limit:Int) async throws -> ZoneChangePage {
        tokenPresent.append(token != nil)
        return try await native.fetchZoneChanges(scope:scope,since:token,limit:limit)
    }
    func flags() -> [Bool] { tokenPresent }
}

public struct DevelopmentProbe: Sendable {
    let configuration: ProbeConfiguration
    public init(configuration:ProbeConfiguration) { self.configuration=configuration }

    public func run() async throws {
        var stage = "signature-and-account"
        var conflictOwned:ProbeContext?
        do {
            let context = try await ProbeContext.establish(configuration)
            print("PASS \(stage)")
            // Only synthetic local data goes into a newly created private
            // scratch directory. Retain it on failure, never touch app data.
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitCacheProbeLocal-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at:scratch,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])

            stage = "fresh-zone"
            try await context.requireZoneMissing()
            let created = try await context.checked { try await context.database.save(CKRecordZone(zoneID:context.zone)) }
            try require(created.zoneID == context.zone && created.capabilities.contains(.atomic))
            try require(try await context.inventory().isEmpty,.zoneNotProvenEmpty)
            if configuration.effectiveTrialMode == .conflictHandlers && configuration.cleanupOnSuccess {conflictOwned=context}
            print("PASS \(stage)")

            stage = "seed"
            let records = try ["a","b","c","d","e"].map {
                try configuration.seedRecord(label:$0,zone:context.zone)
            }
            let seeded = try await context.nativeModify(saving:records,deleting:[])
            for (index, record) in records.enumerated() {
                guard let result = seeded.saveResults[record.recordID] else { throw ProbeFailure.unexpectedResult }
                try context.verifyRecord(result.get(),id:record.recordID,value:Int64(index+1))
            }
            print("PASS \(stage)")

            let finalValues: [String:Int64]
            switch configuration.effectiveTrialMode {
            case .baseline:
                stage = "write-back-restart"
                let wb = scratch.appendingPathComponent("write-back.sqlite")
                try await queueWriteBack(context,file:wb)
                try await resumeWriteBack(context,file:wb)
                print("PASS \(stage)")

                stage = "write-through"
                let wt = scratch.appendingPathComponent("write-through.sqlite")
                try await writeThrough(context,file:wt)
                print("PASS \(stage)")

                stage = "query-and-projection"
                try await queryAndProjection(context,file:scratch.appendingPathComponent("query.sqlite"))
                print("PASS \(stage)")

                stage = "atomic-group-delete"
                try await groupDelete(context,file:wt)
                print("PASS \(stage)")

                stage = "competing-cas"
                try await competingCAS(context,file:scratch.appendingPathComponent("competing.sqlite"))
                print("PASS \(stage)")

                stage = "delta-restart"
                let delta = scratch.appendingPathComponent("delta.sqlite")
                try await seedDelta(context,file:delta)
                try await mutateForDelta(context)
                try await resumedDelta(context,file:delta)
                print("PASS \(stage)")
                finalValues = ["a":41,"b":32,"e":55]
            case .groupedWriteBack:
                stage = "native-full-batch-editable-copy"
                try await GroupedDevelopmentProbe.fullBatch(context,file:scratch.appendingPathComponent("full-batch.sqlite"))
                print("PASS \(stage)")
                stage = "group-queue-reopen"
                let wb=scratch.appendingPathComponent("groups.sqlite")
                let queued=try await GroupedDevelopmentProbe.queue(context,file:wb)
                try await GroupedDevelopmentProbe.resume(context,file:wb,proof:queued)
                print("PASS \(stage)")
                stage = "group-competing-cas"
                try await GroupedDevelopmentProbe.staleCAS(context,file:scratch.appendingPathComponent("group-stale.sqlite"))
                print("PASS \(stage)")
                stage = "group-lost-ack-reopen"
                let lostFile=scratch.appendingPathComponent("group-lost.sqlite")
                let lost=try await GroupedDevelopmentProbe.dropAck(context,file:lostFile)
                try await GroupedDevelopmentProbe.resumeDropped(context,file:lostFile,proof:lost)
                print("PASS \(stage)")
                finalValues = GroupedProbeFixture.finalValues
            case .conflictHandlers:
                stage = "native-conflict-handlers"
                try await ConflictDevelopmentProbe.run(context,scratch:scratch)
                print("PASS \(stage)")
                finalValues = ConflictDevelopmentProbe.finalValues
            }

            stage = "final-inventory"
            let expected=Set(finalValues.keys.map(context.id))
            try require(try await context.inventory() == expected,.unexpectedZoneInventory)
            for (label,value) in finalValues {try context.verifyRecord(try await context.read(context.id(label)),id:context.id(label),value:value)}
            print("PASS \(stage)")

            if configuration.cleanupOnSuccess {
                stage = "cleanup-exact-owned-zone"
                try await context.verify()
                // Recheck immediately before deletion. The SDK has no
                // atomic compare-and-delete zone API: the exact fresh UUID
                // zone must be reserved for this probe alone.
                try require(try await context.inventory() == expected,.unexpectedZoneInventory)
                for (label,value) in finalValues {try context.verifyRecord(try await context.read(context.id(label)),id:context.id(label),value:value)}
                // Fresh absence, creation response, empty check and final
                // exact synthetic inventory above are required in this run.
                // Deletion dispatch consumes ownership marker; never retry.
                conflictOwned=nil
                let deleted = try await context.checked {
                    try await context.database.deleteRecordZone(withID:context.zone)
                }
                try require(deleted == context.zone,.cleanupNotConfirmed)
                try await context.requireZoneMissing()
                print("PASS \(stage)")
                stage = "local-scratch-cleanup"
                try FileManager.default.removeItem(at:scratch)
            } else {
                print("RETAINED synthetic zone and private scratch; cleanup was not enabled")
            }
            print("PASS all requested stages")
        } catch {
            printRedactedFailure(error,stage:stage)
            if let context=conflictOwned {
                do {
                    try await context.verify()
                    let inventory=try await context.inventory()
                    try require(inventory.isSubset(of:Set(["a","b","c","d","e"].map(context.id))),.unexpectedZoneInventory)
                    for id in inventory {
                        let record=try await context.read(id)
                        guard let number=context.count(record),
                              ConflictDevelopmentProbe.allowedFailureValues[String(id.recordName.dropFirst("synthetic-".count))]?.contains(number)==true
                        else {throw ProbeFailure.unexpectedZoneInventory}
                        try context.verifyRecord(record,id:id,value:number)
                    }
                    try require(try await context.inventory()==inventory,.unexpectedZoneInventory)
                    conflictOwned=nil
                    let deleted=try await context.checked {try await context.database.deleteRecordZone(withID:context.zone)}
                    try require(deleted==context.zone,.cleanupNotConfirmed)
                    try await context.requireZoneMissing()
                    print("PASS exact isolated conflict trial cleanup after failure")
                } catch {
                    printRedactedFailure(error,stage:"conflict-failure-cleanup")
                    print("STOP; cleanup not confirmed; no retry")
                }
            } else {
                print("STOP; no automatic retry or failure cleanup; if created, the exact designated synthetic zone may remain")
            }
            throw error
        }
    }

    private func queueWriteBack(_ c:ProbeContext,file:URL) async throws {
        let db = try await c.makeDatabase(file:file,readPolicy:.cacheOnly,writePolicy:.writeBack)
        let id = c.id("a"), original = try await db.refreshRecord(for:id)
        try require(c.count(original) == 1 && original.recordChangeTag == nil)
        c.set(11,on:original)
        let pending = try await db.save(original)
        try require(c.count(pending) == 11 && pending.recordChangeTag == nil)
        guard case .pending(_, .queued) = try await db.syncStatus(for:id) else { throw ProbeFailure.unexpectedResult }
        try c.verifyRecord(try await c.read(id),id:id,value:1)
        await db.deactivate()
    }
    private func resumeWriteBack(_ c:ProbeContext,file:URL) async throws {
        // New cache/lease, same owner-controlled synthetic SQLite path.
        let db = try await c.makeDatabase(file:file,readPolicy:.cacheOnly,writePolicy:.writeBack)
        let id = c.id("a")
        try require(c.count(try await db.record(for:id)) == 11)
        guard case .pending(_, .queued) = try await db.syncStatus(for:id) else { throw ProbeFailure.unexpectedResult }
        try c.verifyRecord(try await c.read(id),id:id,value:1)
        let synced = try await db.synchronize()
        let localStatus = try await db.syncStatus()
        try require(synced.acknowledged == 1 && localStatus.pendingRecords == 0)
        try c.verifyRecord(try await c.read(id),id:id,value:11)
        await db.deactivate()
    }
    private func writeThrough(_ c:ProbeContext,file:URL) async throws {
        let db = try await c.makeDatabase(file:file,readPolicy:.remoteConfirmed,writePolicy:.writeThrough)
        let id = c.id("b"), original = try await db.record(for:id)
        try c.verifyRecord(original,id:id,value:2)
        let previousTag = original.recordChangeTag
        c.set(22,on:original)
        let result = try await db.save(original)
        try c.verifyRecord(result,id:id,value:22)
        try require(result.recordChangeTag != previousTag)
        try c.verifyRecord(try await c.read(id),id:id,value:22)
        try require((try await db.syncStatus()).pendingRecords == 0)
        await db.deactivate()
    }
    private func queryAndProjection(_ c:ProbeContext,file:URL) async throws {
        let db = try await c.makeDatabase(file:file,readPolicy:.cacheOnly,writePolicy:.writeBack)
        let query = try configuration.queryForFixture()
        let expectedValues: [String:Int64] = ["synthetic-a":11,"synthetic-b":22,"synthetic-c":3,
                                              "synthetic-d":4,"synthetic-e":5]
        let expected = Set(["a","b","c","d","e"].map { c.id($0) })
        var page = try await db.records(matching:query,inZoneWith:c.zone,desiredKeys:nil,resultsLimit:2)
        var seen = Set<CKRecord.ID>()
        var ordered: [String] = []
        var pages = 0, sawCursor = false
        while true {
            pages += 1
            try require(pages <= 5)
            for (id,result) in page.matchResults {
                try require(expected.contains(id) && seen.insert(id).inserted)
                let record = try result.get()
                guard let expectedValue = expectedValues[id.recordName] else { throw ProbeFailure.unexpectedResult }
                try c.verifyRecord(record,id:id,value:expectedValue)
                ordered.append(id.recordName)
                do { _ = try await db.save(record); throw ProbeFailure.unexpectedResult }
                catch let error as CacheError where error == .unverifiedWriteBase {}
            }
            guard let cursor = page.queryCursor else { break }
            sawCursor = true
            page = try await db.records(continuingMatchFrom:cursor,desiredKeys:nil,resultsLimit:2)
        }
        try require(sawCursor && seen == expected)
        if let expectedOrder = configuration.expectedQueryOrder { try require(ordered == expectedOrder) }
        let id = c.id("a")
        let metadata = try await db.records(for:[id],desiredKeys:[])
        guard let systemOnly = try metadata[id]?.get() else { throw ProbeFailure.unexpectedResult }
        try require(systemOnly.allKeys().isEmpty && systemOnly.recordChangeTag != nil)
        let selected = try await db.records(for:[id],desiredKeys:[configuration.numberField])
        guard let projected = try selected[id]?.get() else { throw ProbeFailure.unexpectedResult }
        try require(c.count(projected) == 11 && projected[configuration.textField] == nil)
        if let field = configuration.sortDateField { try require(projected[field] == nil) }
        do { _ = try await db.save(projected); throw ProbeFailure.unexpectedResult }
        catch let error as CacheError where error == .unverifiedWriteBase {}
        do { _ = try await db.record(for:id); throw ProbeFailure.unexpectedResult }
        catch let error as CacheError where error == .cacheMiss {}
        try require((try await db.syncStatus()).pendingRecords == 0)
        await db.deactivate()
    }
    private func groupDelete(_ c:ProbeContext,file:URL) async throws {
        let db = try await c.makeDatabase(file:file,readPolicy:.remoteConfirmed,writePolicy:.writeThrough)
        let b = try await db.record(for:c.id("b")), d = c.id("d"),
            third = try await db.record(for:c.id("c"))
        c.set(32,on:b); c.set(33,on:third)
        let result = try await db.modifyRecords(saving:[b,third],deleting:[d],
                                                savePolicy:.ifServerRecordUnchanged,atomically:true)
        guard let savedB = try result.saveResults[b.recordID]?.get(),
              let savedC = try result.saveResults[third.recordID]?.get(),
              let deleted = result.deleteResults[d] else { throw ProbeFailure.unexpectedResult }
        try deleted.get()
        try c.verifyRecord(savedB,id:b.recordID,value:32); try c.verifyRecord(savedC,id:third.recordID,value:33)
        try await c.expectMissing(d)
        try c.verifyRecord(try await c.read(b.recordID),id:b.recordID,value:32)
        try c.verifyRecord(try await c.read(third.recordID),id:third.recordID,value:33)
        await db.deactivate()
    }
    private func competingCAS(_ c:ProbeContext,file:URL) async throws {
        let latch = RaceLatch(), backend = CompetingCASBackend(context:c,native:c.writer,latch:latch)
        let cache = try CloudKitCache(fileURL:file,backend:backend,writeMode:.enabled,exclusiveOwner:true)
        let db = try await CloudKitCacheDatabase.connect(cache:cache,expectedScope:c.scope,readPolicy:.remoteConfirmed,writePolicy:.writeThrough)
        let a = try await db.record(for:c.id("a")), e = try await db.record(for:c.id("e"))
        c.set(99,on:a); c.set(99,on:e)
        do {
            let response = try await db.modifyRecords(saving:[a,e],deleting:[],savePolicy:.ifServerRecordUnchanged,atomically:true)
            try AtomicCASRejection.validate(saveResults:response.saveResults,deleteResults:response.deleteResults,
                                           stale:a.recordID,other:e.recordID)
            print("CAS rejection shape=per-id-all-failure")
        } catch let error as CKError {
            try AtomicCASRejection.validate(thrown:error,stale:a.recordID,other:e.recordID)
            print("CAS rejection shape=top-level-cloudkit-error")
        }
        try require(await latch.consumed(),.wrongAtomicOutcome)
        try c.verifyRecord(try await c.read(c.id("a")),id:c.id("a"),value:41)
        try c.verifyRecord(try await c.read(c.id("e")),id:c.id("e"),value:5)
        await db.deactivate()
    }
    private func seedDelta(_ c:ProbeContext,file:URL) async throws {
        let trace = DeltaTrace(native:c.reader)
        let cache = try CloudKitCache(fileURL:file,backend:trace)
        let session = try await cache.activate(expected:c.scope)
        let initial = try await cache.refreshZone(session:session,maxPages:4,pageLimit:100)
        let flags = await trace.flags()
        try require(initial.outcome == .complete && flags.first == false)
        await cache.deactivate()
    }
    private func mutateForDelta(_ c:ProbeContext) async throws {
        let e = try await c.read(c.id("e"))
        c.set(55,on:e)
        let response = try await c.nativeModify(saving:[e],deleting:[c.id("c")])
        guard let saved = try response.saveResults[e.recordID]?.get(),
              let deleted = response.deleteResults[c.id("c")] else { throw ProbeFailure.unexpectedResult }
        try deleted.get()
        try c.verifyRecord(saved,id:e.recordID,value:55)
    }
    private func resumedDelta(_ c:ProbeContext,file:URL) async throws {
        let trace = DeltaTrace(native:c.reader)
        let cache = try CloudKitCache(fileURL:file,backend:trace)
        let session = try await cache.activate(expected:c.scope)
        let result = try await cache.refreshZone(session:session,maxPages:4,pageLimit:100)
        let flags = await trace.flags()
        try require(result.outcome == .complete && flags.first == true)
        guard case .hit(let row) = try await cache.cachedRecord(id:RecordID(c.id("e")),session:session) else { throw ProbeFailure.unexpectedResult }
        try require(row.snapshot.fields[configuration.numberField] == .integer(55))
        if let field = configuration.sortDateField, let expected = configuration.fixtureDate(recordName:c.id("e").recordName) {
            try require(row.snapshot.fields[field] == .date(expected))
        }
        try require(try await cache.cachedRecord(id:RecordID(c.id("c")),session:session) == .miss)
        await cache.deactivate()
    }
}
