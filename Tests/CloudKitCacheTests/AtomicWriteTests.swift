// SPDX-License-Identifier: Apache-2.0
import CloudKit
import CSQLite
import Foundation
import XCTest
@testable import CloudKitCache

private actor AtomicFixture: CloudAtomicWriteBackend {
    enum Failure: Error { case offline, stale, lostReply }
    var scope: CacheScope
    var records: [RecordID: RecordSnapshot] = [:]
    var sends = 0
    var fetches = 0
    var atomic = true
    var loseReply = false
    var rejectAtDispatch = false
    var online = true
    var waitAtDispatch = false
    var continuation: CheckedContinuation<Void, Never>?
    init(_ scope: CacheScope) { self.scope = scope }
    func verifiedScope() async throws -> CacheScope { scope }
    func setScope(_ s: CacheScope) { scope = s }
    func seed(_ row: RecordSnapshot) { records[row.id] = row }
    func counts() -> [Int] { [sends, fetches] }
    func setAtomic(_ yes: Bool) { atomic = yes }
    func setLost() { loseReply = true }
    func setReject() { rejectAtDispatch = true }
    func setOffline() { online = false }
    func pause() { waitAtDispatch = true }
    func entered() -> Bool { continuation != nil }
    func resume() { continuation?.resume(); continuation = nil }
    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        fetches += 1
        guard online, self.scope == scope else { throw Failure.offline }
        if let row = records[id] { return .record(.init(snapshot: row, completeness: .complete)) }
        return .confirmedMissing(id)
    }
    func saveRecord(_ request: RecordSaveRequest, scope: CacheScope) async throws -> ConfirmedRecord {
        throw Failure.offline // the online atomic path must not split to saveRecord
    }
    func supportsAtomicWrites(scope: CacheScope) async throws -> Bool { atomic }
    func modifyRecords(saving: [RecordSaveRequest], deleting: [RecordID],
                       scope: CacheScope) async throws -> NativeRecordModificationResult {
        sends += 1
        if waitAtDispatch { await withCheckedContinuation { continuation = $0 } }
        guard self.scope == scope, online else { throw Failure.offline }
        if rejectAtDispatch { throw Failure.stale }
        for request in saving {
            switch request.base {
            case .existing(let row):
                guard records[row.id]?.changeTag == row.changeTag else { throw Failure.stale }
            case .confirmedAbsent:
                guard records[request.draft.id] == nil else { throw Failure.stale }
            }
        }
        var saves: [CKRecord.ID: Result<CKRecord, Error>] = [:]
        var deletes: [CKRecord.ID: Result<Void, Error>] = [:]
        for request in saving {
            let draft = request.draft
            let snapshot = RecordSnapshot(id: draft.id, recordType: draft.recordType,
                                          changeTag: "tag-\(sends)", fields: draft.fields)
            records[draft.id] = snapshot
            // The fake is deliberately unversioned, so its native result can
            // test identity/dictionaries but must never enter confirmed cache.
            let record = try NativeCloudKitWriteBackend.materialize(
                .init(revision: UUID(), draft: draft, base: .confirmedAbsent), scope: scope)
            saves[draft.id.cloudKitID] = .success(record)
        }
        for id in deleting { records.removeValue(forKey: id); deletes[id.cloudKitID] = .success(()) }
        if loseReply { throw Failure.lostReply }
        return (saves, deletes)
    }
    func rows() -> [RecordID: RecordSnapshot] { records }
}

@MainActor
final class AtomicWriteTests: XCTestCase {
    private func scope(_ account: String = "synthetic") throws -> CacheScope {
        try .init(container: "iCloud.example.atomic", environment: .development, accountRecordName: account,
                  zoneName: "ExampleZone", zoneOwnerName: "ExampleOwner")
    }
    private func row(_ name: String, _ s: CacheScope, value: Int64 = 0) -> RecordSnapshot {
        .init(id: .init(recordName: name, zoneName: s.zoneName, zoneOwnerName: s.zoneOwnerName),
              recordType: "Example", changeTag: "initial", fields: ["count": .integer(value)])
    }
    private func fixture(_ s: CacheScope, _ rows: [RecordSnapshot], policy: CloudKitWritePolicy = .writeBack,
                         online: OnlineAtomicOperations = .allowed, exclusive: Bool = true,
                         enabled: LocalWriteMode = .enabled) async throws ->
        (CloudKitCacheDatabase, CloudKitCache, CacheSession, AtomicFixture, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitCacheAtomicSynthetic-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("store.sqlite")
        let fake = AtomicFixture(s)
        for row in rows { await fake.seed(row) }
        let cache = try CloudKitCache(fileURL: url, backend: fake, writeMode: enabled, exclusiveOwner: exclusive)
        let lease = try await cache.activate(expected: s)
        for row in rows { _ = try await cache.refresh(id: row.id, session: lease) }
        let db = CloudKitCacheDatabase(cache: cache, session: lease, readPolicy: .cacheOnly,
                                       writePolicy: policy, onlineAtomicOperations: online)
        return (db, cache, lease, fake, url)
    }
    private func expect(_ value: CacheError, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected \(value)") }
        catch { XCTAssertEqual(error as? CacheError, value) }
    }
    private func edit(_ db: CloudKitCacheDatabase, _ snapshot: RecordSnapshot, count: Int64) async throws -> CKRecord {
        let record = try await db.record(for: snapshot.id.cloudKitID)
        record["count"] = NSNumber(value: count)
        return record
    }
    func testWriteBackAndIndependentReadPolicy() async throws {
        let s = try scope(), a = row("a", s)
        let (db, _, _, fake, _) = try await fixture(s, [a], online: .disabled)
        XCTAssertEqual(db.writePolicy, .writeBack); XCTAssertEqual(db.readPolicy, .cacheOnly)
        let record = try await edit(db, a, count: 7)
        await fake.setOffline()
        let accepted = try await db.save(record)
        XCTAssertNil(accepted.recordChangeTag)
        guard case .pending = try await db.syncStatus(for: a.id.cloudKitID) else { XCTFail(); return }
        let counts = await fake.counts(); XCTAssertEqual(counts[0], 0)
    }
    func testAtomicMixedNativeResultAndCascadeInvalidation() async throws {
        let s = try scope(), a = row("a", s), b = row("b", s), c = row("c", s), unrelated = row("other", s)
        let (db, cache, lease, fake, _) = try await fixture(s, [a,b,c,unrelated])
        let first = try await edit(db, a, count: 8), second = try await edit(db, b, count: 9)
        let result = try await db.modifyRecords(saving: [first, second], deleting: [c.id.cloudKitID])
        XCTAssertEqual((try result.saveResults[a.id.cloudKitID]!.get()["count"] as? NSNumber)?.intValue, 8)
        XCTAssertEqual((try result.saveResults[b.id.cloudKitID]!.get()["count"] as? NSNumber)?.intValue, 9)
        try result.deleteResults[c.id.cloudKitID]!.get()
        let calls = await fake.counts(); XCTAssertEqual(calls[0], 1)
        let remote = await fake.rows()
        XCTAssertNil(remote[c.id]); XCTAssertEqual(remote[a.id]?.fields["count"], .integer(8))
        XCTAssertEqual(remote[unrelated.id], unrelated)
        let lookup = try await cache.record(id: unrelated.id, session: lease)
        XCTAssertEqual(lookup, .confirmed(.miss)) // unknown cascade scope
        let saved = try await cache.record(id: a.id, session: lease)
        XCTAssertEqual(saved, .confirmed(.miss)) // fake success metadata not cached
        let status = try await db.syncStatus(); XCTAssertEqual(status.pendingRecords, 0)
    }
    func testPendingWorkAndInvalidArgumentsStopBeforeEffects() async throws {
        let s = try scope(), a = row("a", s), b = row("b", s)
        let (db, _, _, fake, _) = try await fixture(s, [a,b])
        let record = try await edit(db, a, count: 3)
        let before = await fake.counts()
        await expect(.duplicateIdentifier) { _ = try await db.modifyRecords(saving: [record], deleting: [a.id.cloudKitID]) }
        await expect(.notImplemented) { _ = try await db.modifyRecords(saving: [record], deleting: [b.id.cloudKitID], atomically: false) }
        _ = try await db.save(record)
        await expect(.pendingWork) { _ = try await db.deleteRecord(withID: b.id.cloudKitID) }
        let after = await fake.counts(); XCTAssertEqual(after, before)
    }
    func testDeleteIsOnlineOnlyAndNoRetryAfterLostReply() async throws {
        let s = try scope(), a = row("a", s)
        let (db, cache, lease, fake, _) = try await fixture(s, [a])
        await fake.setLost()
        do { _ = try await db.deleteRecord(withID: a.id.cloudKitID); XCTFail("lost reply must throw") }
        catch { XCTAssertEqual(error as? AtomicFixture.Failure, .lostReply) }
        let remote = await fake.rows(); XCTAssertNil(remote[a.id])
        let local = try await cache.record(id: a.id, session: lease); XCTAssertEqual(local, .confirmed(.miss))
        let counts = await fake.counts(); XCTAssertEqual(counts[0], 1)
        do { _ = try await db.refreshRecord(for: a.id.cloudKitID); XCTFail("verified missing") }
        catch { XCTAssertEqual((error as NSError).code, CKError.Code.unknownItem.rawValue) }
        let after = await fake.counts(); XCTAssertEqual(after[0], 1)
    }
    func testAtomicRejectionNotSplitAndNoSideEffectsOnMissingCapability() async throws {
        let s = try scope(), a = row("a", s), b = row("b", s)
        let (db, _, _, fake, _) = try await fixture(s, [a,b], policy: .writeThrough)
        let first = try await edit(db,a,count: 5), second = try await edit(db,b,count: 6)
        await fake.setAtomic(false)
        await expect(.notImplemented) { _ = try await db.modifyRecords(saving: [first,second], deleting: []) }
        let before = await fake.counts(); XCTAssertEqual(before[0], 0)
        await fake.setAtomic(true); await fake.setReject()
        do { _ = try await db.modifyRecords(saving: [first,second], deleting: []); XCTFail("atomic rejection") }
        catch { XCTAssertEqual(error as? AtomicFixture.Failure, .stale) }
        let counts = await fake.counts(); XCTAssertEqual(counts[0], 1)
        let rows = await fake.rows(); XCTAssertEqual(rows[a.id], a); XCTAssertEqual(rows[b.id], b)
    }
    func testExclusiveOwnerAndReadOnlyGuard() async throws {
        let s = try scope(), a = row("a", s)
        let (db, _, _, fake, url) = try await fixture(s,[a], exclusive: true, enabled: .disabled)
        // Even a read-only second library connection cannot enter this store.
        XCTAssertThrowsError(try CloudKitCache(fileURL: url, backend: fake)) { XCTAssertEqual($0 as? CacheError, .storeInUse) }
        await expect(.writesDisabled) { _ = try await db.deleteRecord(withID: a.id.cloudKitID) }
        let (shared, _, _, transport, _) = try await fixture(s,[a], exclusive: false)
        await expect(.exclusiveOwnerRequired) { _ = try await shared.deleteRecord(withID: a.id.cloudKitID) }
        let calls = await transport.counts(); XCTAssertEqual(calls[0],0)
    }
    func testBusyAndAccountChangeDuringDispatchDoNotExposeOutcome() async throws {
        let s = try scope(), a = row("a", s), b = row("b", s)
        let (db, cache, lease, fake, _) = try await fixture(s,[a,b])
        await fake.pause()
        let task = Task { try await db.deleteRecord(withID: a.id.cloudKitID) }
        for _ in 0..<200 { if await fake.entered() { break }; try await Task.sleep(for: .milliseconds(5)) }
        guard await fake.entered() else { task.cancel(); XCTFail("dispatch did not begin"); return }
        await expect(.refreshInProgress) { _ = try await cache.save(.init(snapshot: b), completeness: .complete, session: lease) }
        await expect(.refreshInProgress) { _ = try await cache.refresh(id: b.id, session: lease) }
        let other = try scope("other"); await fake.setScope(other)
        _ = try await cache.activate(expected: other)
        await fake.resume()
        do { _ = try await task.value; XCTFail("revoked lease") } catch {}
        let calls = await fake.counts(); XCTAssertEqual(calls[0],1)
        await expect(.unverifiedScope) { _ = try await db.record(for: a.id.cloudKitID) }
    }

    func testPreDispatchSQLiteFailurePreventsRemoteDelete() async throws {
        let s = try scope(), a = row("a", s), b = row("b", s)
        let (db, cache, lease, fake, url) = try await fixture(s,[a,b])
        // Fault injection on a synthetic SQLite file only: prove that a
        // failed pre-dispatch transaction cannot reach the transport.
        var sql: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &sql, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        guard let sql else { XCTFail(); return }
        defer { sqlite3_close(sql) }
        XCTAssertEqual(sqlite3_exec(sql, "CREATE TRIGGER refuse_delete BEFORE DELETE ON records BEGIN SELECT RAISE(ABORT,'synthetic failure'); END;", nil,nil,nil), SQLITE_OK)
        do { _ = try await db.deleteRecord(withID: a.id.cloudKitID); XCTFail("invalidation should fail") } catch {}
        let calls = await fake.counts(); XCTAssertEqual(calls[0],0)
        let remote = await fake.rows(); XCTAssertEqual(remote[a.id],a)
        let local = try await cache.record(id: a.id, session: lease)
        if case .confirmed(.hit(let cached)) = local { XCTAssertEqual(cached.snapshot,a) }
        else { XCTFail("failed preflight must roll back") }
    }

    func testWriteThroughSingleNativeResultWithoutFabricatedCacheMetadata() async throws {
        let s = try scope(), a = row("a", s)
        let (db, cache, lease, fake, _) = try await fixture(s,[a],policy: .writeThrough)
        let stream = try await db.events()
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        let record = try await edit(db,a,count:3)
        let saved = try await db.save(record)
        XCTAssertEqual((saved["count"] as? NSNumber)?.intValue,3)
        let calls = await fake.counts(); XCTAssertEqual(calls[0],1)
        let remote = await fake.rows(); XCTAssertEqual(remote[a.id]?.fields["count"],.integer(3))
        let local = try await cache.record(id: a.id, session: lease)
        XCTAssertEqual(local,.confirmed(.miss))
        // AsyncStream coalesces, so the final event must preserve the
        // publication failure instead of overwriting it with statusChanged.
        let event = await iterator.next()
        XCTAssertEqual(event?.reason,.cachePublicationFailed)
    }

    func testInvalidScopeBoundsUnsupportedFieldAndStalePreflightDoNotSend() async throws {
        let s = try scope(), a = row("a",s), b = row("b",s)
        let (db, _, _, fake, _) = try await fixture(s,[a,b])
        let first = try await edit(db,a,count:3)
        let foreign = CKRecord.ID(recordName: "foreign", zoneID: .init(zoneName: "OtherZone", ownerName: s.zoneOwnerName))
        await expect(.invalidIdentifier) { _ = try await db.modifyRecords(saving:[first],deleting:[foreign]) }
        let many = (0..<101).map { CKRecord.ID(recordName:"id-\($0)",zoneID:a.id.cloudKitID.zoneID) }
        await expect(.limitExceeded) { _ = try await db.modifyRecords(saving:[],deleting:many) }
        first["data"] = Data(repeating: 1, count: 850_000) as NSData
        await expect(.limitExceeded) { _ = try await db.modifyRecords(saving:[first],deleting:[b.id.cloudKitID]) }
        first["data"] = nil
        let stale = RecordSnapshot(id:a.id,recordType:a.recordType,changeTag:"newer",fields:["count":.integer(8)])
        await fake.seed(stale)
        await expect(.writeConflict) { _ = try await db.modifyRecords(saving:[first],deleting:[b.id.cloudKitID]) }
        let calls = await fake.counts(); XCTAssertEqual(calls[0],0)
        let rows = await fake.rows(); XCTAssertEqual(rows[b.id],b)
    }
}
