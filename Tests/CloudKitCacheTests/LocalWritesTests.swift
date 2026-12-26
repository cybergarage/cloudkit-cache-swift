// SPDX-License-Identifier: Apache-2.0
import CloudKit
import CSQLite
import Foundation
import XCTest
@testable import CloudKitCache

private actor WriteFixture: CloudWriteBackend {
    enum Fault: Error { case offline, responseLost }
    enum Behavior { case normal, failBeforeCommit, commitThenLoseReply, holdAfterCommit }
    private var current: CacheScope
    private var server: [CacheScope: [RecordID: RecordSnapshot]] = [:]
    private var available = true
    private var behavior: Behavior = .normal
    private var submissions: [RecordSaveRequest] = []
    private var revision = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var observed: CheckedContinuation<Void, Never>?
    private var deltas: [ZoneChangePage] = []

    init(scope: CacheScope) { current = scope }
    func setScope(_ scope: CacheScope) { current = scope }
    func setOnline(_ online: Bool) { available = online }
    func setBehavior(_ behavior: Behavior) { self.behavior = behavior }
    func seed(_ record: RecordSnapshot, scope: CacheScope) { server[scope, default: [:]][record.id] = record }
    func erase(_ id: RecordID, scope: CacheScope) { server[scope]?.removeValue(forKey: id) }
    func requestLog() -> [RecordSaveRequest] { submissions }
    func waitForSend() async {
        if waiting != nil { return }
        await withCheckedContinuation { observed = $0 }
    }
    func releaseSend() { waiting?.resume(); waiting = nil }
    func enqueueDelta(_ page: ZoneChangePage) { deltas.append(page) }
    func zonePage(scope: CacheScope) throws -> ZoneChangePage {
        guard scope == current, !deltas.isEmpty else { throw Fault.offline }
        return deltas.removeFirst()
    }

    func verifiedScope() async throws -> CacheScope { current }

    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        guard available, scope == current else { throw Fault.offline }
        if let value = server[scope]?[id] { return .record(.init(snapshot: value, completeness: .complete)) }
        return .confirmedMissing(id)
    }

    func saveRecord(_ request: RecordSaveRequest, scope: CacheScope) async throws -> ConfirmedRecord {
        guard available, scope == current else { throw Fault.offline }
        submissions.append(request)
        let mode = behavior
        behavior = .normal
        if mode == .failBeforeCommit { throw Fault.responseLost }
        let draft = request.draft
        switch request.base {
        case .confirmedAbsent: guard server[scope]?[draft.id] == nil else { throw WriteBackendFailure.conflict }
        case .existing(let base): guard server[scope]?[draft.id]?.changeTag == base.changeTag else { throw WriteBackendFailure.conflict }
        }
        revision += 1
        let saved = RecordSnapshot(id: draft.id, recordType: draft.recordType, changeTag: "remote-\(revision)", fields: draft.fields)
        server[scope, default: [:]][draft.id] = saved
        if mode == .commitThenLoseReply { throw Fault.responseLost }
        if mode == .holdAfterCommit {
            await withCheckedContinuation { waiting = $0; observed?.resume(); observed = nil }
        }
        return .init(snapshot: saved, completeness: .complete)
    }
}

private struct DeltaWriter: CloudWriteBackend, ZoneDeltaBackend {
    let fixture: WriteFixture
    let zoneTokenFormat = "synthetic.delta.write.v1"
    func verifiedScope() async throws -> CacheScope { try await fixture.verifiedScope() }
    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord { try await fixture.fetchRecord(id: id, scope: scope) }
    func saveRecord(_ request: RecordSaveRequest, scope: CacheScope) async throws -> ConfirmedRecord { try await fixture.saveRecord(request, scope: scope) }
    func fetchZoneChanges(scope: CacheScope, since token: ZoneChangeToken?, limit: Int) async throws -> ZoneChangePage {
        try await fixture.zonePage(scope: scope)
    }
}

@MainActor
final class LocalWritesTests: XCTestCase {
    private func scope(_ account: String = "synthetic-account") throws -> CacheScope {
        try .init(container: "iCloud.example.write", environment: .development, accountRecordName: account,
                  zoneName: "ExampleZone", zoneOwnerName: "ExampleOwner")
    }
    private func row(_ name: String = "row", scope: CacheScope, value: Int64 = 0, tag: String = "original") -> RecordSnapshot {
        .init(id: .init(recordName: name, zoneName: scope.zoneName, zoneOwnerName: scope.zoneOwnerName),
              recordType: "Example", changeTag: tag, fields: ["count": .integer(value)])
    }
    private func draft(_ row: RecordSnapshot, _ value: Int64) -> RecordDraft {
        .init(id: row.id, recordType: row.recordType, fields: ["count": .integer(value)])
    }
    private func temp() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitCacheWriteSynthetic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("durable.sqlite")
    }
    private func cache(_ url: URL, _ backend: any CloudRecordBackend) throws -> CloudKitCache {
        try CloudKitCache(fileURL: url, backend: backend, writeMode: .enabled)
    }
    private func expect(_ expected: CacheError, _ action: () async throws -> Void) async {
        do { try await action(); XCTFail("Expected \(expected)") }
        catch { XCTAssertEqual(error as? CacheError, expected) }
    }
    private func pending(_ cache: CloudKitCache, _ id: RecordID, _ session: CacheSession,
                         file: StaticString = #filePath, line: UInt = #line) async throws -> PendingRecord {
        guard case .pending(let value) = try await cache.record(id: id, session: session) else {
            XCTFail("Expected pending projection", file: file, line: line); throw CacheError.invalidRecord
        }
        return value
    }
    private func confirmed(_ cache: CloudKitCache, _ id: RecordID, _ session: CacheSession) async throws -> RecordSnapshot {
        let local = try await cache.record(id: id, session: session)
        switch local {
        case .confirmed(.hit(let row)), .confirmed(.stale(let row)): return row.snapshot
        default: XCTFail("Expected confirmed replica"); throw CacheError.invalidRecord
        }
    }

    func testReadOnlyDefaultAndNoUnverifiedCreationOrPartialSave() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), record = row(scope: s)
        let readonly = try CloudKitCache(fileURL: temp(), backend: fixture)
        let lease = try await readonly.activate(expected: s)
        await expect(.writesDisabled) { _ = try await readonly.save(self.draft(record, 1), completeness: .complete, session: lease) }
        let writable = try cache(temp(), fixture)
        let writableLease = try await writable.activate(expected: s)
        await expect(.unverifiedWriteBase) { _ = try await writable.save(self.draft(record, 1), completeness: .complete, session: writableLease) }
        await expect(.incompleteRecord) { _ = try await writable.save(self.draft(record, 1), completeness: .partial, session: writableLease) }
        let requests = await fixture.requestLog()
        XCTAssertTrue(requests.isEmpty)
    }

    func testOfflineSaveImmediateProjectionAndRelaunchReconnect() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), url = try temp(), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let first = try cache(url, fixture), lease = try await first.activate(expected: s)
        _ = try await first.refresh(id: original.id, session: lease)
        await fixture.setOnline(false)
        let receipt = try await first.save(draft(original, 4), completeness: .complete, session: lease)
        let projection = try await pending(first, original.id, lease)
        XCTAssertEqual(projection.revision, receipt.revision); XCTAssertEqual(projection.draft.fields["count"], .integer(4))
        XCTAssertEqual(projection.state, .queued)
        let old = try await first.cachedRecord(id: original.id, session: lease)
        guard case .hit(let base) = old else { XCTFail("Missing confirmed base"); return }
        XCTAssertEqual(base.snapshot, original)
        let deferred = try await first.synchronize(session: lease)
        XCTAssertEqual(deferred.outcome, .deferred)
        await first.deactivate()

        let reopened = try cache(url, fixture), next = try await reopened.activate(expected: s)
        let restored = try await pending(reopened, original.id, next)
        XCTAssertEqual(restored, projection)
        await fixture.setOnline(true)
        let before = await fixture.requestLog()
        XCTAssertTrue(before.isEmpty) // activating alone does not upload
        let done = try await reopened.synchronize(session: next)
        XCTAssertEqual(done.outcome, .complete); XCTAssertEqual(done.acknowledged, 1)
        let final = try await confirmed(reopened, original.id, next)
        XCTAssertEqual(final.fields["count"], .integer(4))
        let requests = await fixture.requestLog()
        XCTAssertEqual(requests.count, 1); XCTAssertEqual(requests[0].base, .existing(original))
    }

    func testLostAcknowledgementReconcilesWithoutDuplicateSend() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), url = try temp(), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let first = try cache(url, fixture), lease = try await first.activate(expected: s)
        _ = try await first.refresh(id: original.id, session: lease)
        _ = try await first.save(draft(original, 8), completeness: .complete, session: lease)
        await fixture.setBehavior(.commitThenLoseReply)
        let interrupted = try await first.synchronize(session: lease)
        XCTAssertEqual(interrupted.outcome, .deferred)
        let indeterminate = try await pending(first, original.id, lease)
        XCTAssertEqual(indeterminate.state, .reconciling)
        await expect(.pendingWork) {
            try await first.discardPending(id: original.id, expectedLatestRevision: indeterminate.revision, session: lease)
        }
        await first.deactivate()
        let reopened = try cache(url, fixture), next = try await reopened.activate(expected: s)
        let complete = try await reopened.synchronize(session: next)
        XCTAssertEqual(complete.acknowledged, 1)
        let requests = await fixture.requestLog()
        XCTAssertEqual(requests.count, 1)
        let saved = try await confirmed(reopened, original.id, next)
        XCTAssertEqual(saved.fields["count"], .integer(8))
    }

    func testRevisionBWhileAInflightExactAckPromotesNewBase() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        let a = try await cache.save(draft(original, 1), completeness: .complete, session: lease)
        await fixture.setBehavior(.holdAfterCommit)
        let sync = Task { try await cache.synchronize(session: lease, maxMutations: 1) }
        await fixture.waitForSend()
        let b = try await cache.save(draft(original, 2), completeness: .complete, session: lease)
        XCTAssertNotEqual(a.revision, b.revision)
        let visible = try await pending(cache, original.id, lease)
        XCTAssertEqual(visible.revision, b.revision); XCTAssertEqual(visible.draft.fields["count"], .integer(2))
        await fixture.releaseSend()
        let partial = try await sync.value
        XCTAssertEqual(partial.outcome, .morePending); XCTAssertEqual(partial.acknowledged, 1)
        let promoted = try await pending(cache, original.id, lease)
        XCTAssertEqual(promoted.revision, b.revision); XCTAssertEqual(promoted.state, .queued)
        let finished = try await cache.synchronize(session: lease)
        XCTAssertEqual(finished.acknowledged, 1)
        let logs = await fixture.requestLog()
        XCTAssertEqual(logs.map(\.revision), [a.revision, b.revision])
        guard case .existing(let newBase) = logs[1].base else { XCTFail("Missing predecessor base"); return }
        XCTAssertEqual(newBase.fields["count"], .integer(1)); XCTAssertEqual(newBase.changeTag, "remote-1")
        let final = try await confirmed(cache, original.id, lease)
        XCTAssertEqual(final.fields["count"], .integer(2))
    }

    func testNeverSentCoalescesAndExistingRetryOnlySameBase() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        _ = try await cache.save(draft(original, 1), completeness: .complete, session: lease)
        let b = try await cache.save(draft(original, 2), completeness: .complete, session: lease)
        await fixture.setBehavior(.failBeforeCommit)
        _ = try await cache.synchronize(session: lease)
        let again = try await cache.synchronize(session: lease)
        XCTAssertEqual(again.acknowledged, 1)
        let requests = await fixture.requestLog()
        XCTAssertEqual(requests.map(\.revision), [b.revision, b.revision])
        XCTAssertEqual(requests[0].base, requests[1].base)
    }

    func testRemoteChangedOrDeletedNeverOverwriteOrResurrect() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), changed = row("changed", scope: s), erased = row("erased", scope: s)
        await fixture.seed(changed, scope: s); await fixture.seed(erased, scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: changed.id, session: lease)
        _ = try await cache.refresh(id: erased.id, session: lease)
        _ = try await cache.save(draft(changed, 10), completeness: .complete, session: lease)
        _ = try await cache.save(draft(erased, 20), completeness: .complete, session: lease)
        await fixture.seed(row("changed", scope: s, value: 5, tag: "another"), scope: s)
        await fixture.erase(erased.id, scope: s)
        let result = try await cache.synchronize(session: lease)
        XCTAssertEqual(result.outcome, .conflicts); XCTAssertEqual(result.conflicts, 2)
        let p1 = try await pending(cache, changed.id, lease), p2 = try await pending(cache, erased.id, lease)
        XCTAssertEqual(p1.state, .conflict(.serverChanged)); XCTAssertEqual(p2.state, .conflict(.remoteDeleted))
        let requests = await fixture.requestLog()
        XCTAssertTrue(requests.isEmpty)
        await expect(.outboxChanged) {
            try await cache.discardPending(id: changed.id, expectedLatestRevision: UUID(), session: lease)
        }
        try await cache.discardPending(id: changed.id, expectedLatestRevision: p1.revision, session: lease)
        let missing = try await cache.record(id: changed.id, session: lease)
        XCTAssertEqual(missing, .confirmed(.miss))
    }

    func testCreationRequiresProofAndNeverRecreatesAfterIndeterminateMissing() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), record = row(scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        let missing = try await cache.refresh(id: record.id, session: lease)
        XCTAssertEqual(missing, .confirmedMissing)
        _ = try await cache.save(draft(record, 9), completeness: .complete, session: lease)
        await fixture.setBehavior(.failBeforeCommit)
        let first = try await cache.synchronize(session: lease)
        XCTAssertEqual(first.outcome, .deferred)
        let next = try await cache.synchronize(session: lease)
        XCTAssertEqual(next.outcome, .conflicts)
        let final = try await pending(cache, record.id, lease)
        XCTAssertEqual(final.state, .conflict(.ambiguousCreationMissing))
        let requests = await fixture.requestLog()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.base, .confirmedAbsent)
    }

    func testCreationLostCommitAcknowledgementAndPreExistingConflict() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), a = row("new", scope: s), b = row("other", scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: a.id, session: lease)
        _ = try await cache.save(draft(a, 1), completeness: .complete, session: lease)
        await fixture.setBehavior(.commitThenLoseReply)
        _ = try await cache.synchronize(session: lease)
        _ = try await cache.synchronize(session: lease)
        let saved = try await confirmed(cache, a.id, lease)
        XCTAssertEqual(saved.fields["count"], .integer(1))
        _ = try await cache.refresh(id: b.id, session: lease)
        _ = try await cache.save(draft(b, 5), completeness: .complete, session: lease)
        await fixture.seed(row("other", scope: s, value: 5, tag: "externally-created"), scope: s)
        _ = try await cache.synchronize(session: lease)
        let conflict = try await pending(cache, b.id, lease)
        XCTAssertEqual(conflict.state, .conflict(.recordAlreadyExists))
        let requests = await fixture.requestLog()
        XCTAssertEqual(requests.count, 1)
    }

    func testInvalidateAndAccountSwitchPreservePendingAndPreventTransfer() async throws {
        let s = try scope(), other = try scope("other"), fixture = WriteFixture(scope: s), url = try temp(), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let cache = try cache(url, fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        let receipt = try await cache.save(draft(original, 3), completeness: .complete, session: lease)
        try await cache.invalidate(session: lease)
        await fixture.setScope(other)
        let otherLease = try await cache.activate(expected: other)
        let otherValue = try await cache.record(id: original.id, session: otherLease)
        XCTAssertEqual(otherValue, .confirmed(.miss))
        _ = try await cache.synchronize(session: otherLease)
        let noRequests = await fixture.requestLog()
        XCTAssertTrue(noRequests.isEmpty)
        await fixture.setScope(s)
        let restored = try await cache.activate(expected: s)
        let projection = try await pending(cache, original.id, restored)
        XCTAssertEqual(projection.revision, receipt.revision)
        _ = try await cache.synchronize(session: restored)
        let final = try await confirmed(cache, original.id, restored)
        XCTAssertEqual(final.fields["count"], .integer(3))
    }

    func testOversizeLocalSaveAndIncomingFullDeltaNeverEraseOutbox() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), original = row(scope: s)
        let backend = DeltaWriter(fixture: fixture)
        await fixture.seed(original, scope: s)
        let cache = try cache(temp(), backend), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        let receipt = try await cache.save(draft(original, 2), completeness: .complete, session: lease)
        let big = RecordDraft(id: original.id, recordType: original.recordType, fields: ["blob": .data(Data(repeating: 1, count: 1_048_576))])
        await expect(.limitExceeded) { _ = try await cache.save(big, completeness: .complete, session: lease) }
        let token1 = try ZoneChangeToken(data: Data([1])), token2 = try ZoneChangeToken(data: Data([2]))
        let changed = row(scope: s, value: 30, tag: "other")
        await fixture.seed(changed, scope: s)
        await fixture.enqueueDelta(.init(modified: [.init(snapshot: changed, completeness: .complete)], deleted: [], nextToken: token1, moreComing: false))
        _ = try await cache.refreshZone(session: lease)
        let after = try await pending(cache, original.id, lease)
        XCTAssertEqual(after.revision, receipt.revision); XCTAssertEqual(after.draft.fields["count"], .integer(2))
        await fixture.erase(original.id, scope: s)
        await fixture.enqueueDelta(.init(modified: [], deleted: [original.id], nextToken: token2, moreComing: false))
        _ = try await cache.refreshZone(session: lease)
        let still = try await pending(cache, original.id, lease)
        XCTAssertEqual(still, after)
        let remote = try await cache.cachedRecord(id: original.id, session: lease)
        XCTAssertEqual(remote, .miss)
    }

    func testScopeChangeWithInflightAckLeavesAttemptForSameAccount() async throws {
        let s = try scope(), other = try scope("other"), fixture = WriteFixture(scope: s), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        _ = try await cache.save(draft(original, 7), completeness: .complete, session: lease)
        await fixture.setBehavior(.holdAfterCommit)
        let running = Task { try await cache.synchronize(session: lease) }
        await fixture.waitForSend()
        await fixture.setScope(other)
        let otherLease = try await cache.activate(expected: other)
        await expect(.refreshInProgress) { _ = try await cache.synchronize(session: otherLease) }
        await fixture.releaseSend()
        do { _ = try await running.value; XCTFail("Old response accepted") } catch {}
        let absent = try await cache.record(id: original.id, session: otherLease)
        XCTAssertEqual(absent, .confirmed(.miss))
        await fixture.setScope(s)
        let again = try await cache.activate(expected: s)
        let uncertain = try await pending(cache, original.id, again)
        XCTAssertEqual(uncertain.state, .reconciling)
        _ = try await cache.synchronize(session: again)
        let final = try await confirmed(cache, original.id, again)
        XCTAssertEqual(final.fields["count"], .integer(7))
        let requests = await fixture.requestLog()
        XCTAssertEqual(requests.count, 1)
    }

    private func executeSyntheticSQL(_ sql: String, at file: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(file.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let connection else { throw CacheError.databaseFailure(SQLITE_CANTOPEN) }
        defer { sqlite3_close(connection) }
        let rc = sqlite3_exec(connection, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw CacheError.databaseFailure(rc) }
    }

    func testAcknowledgementTransactionRollbackRetainsPendingAndOldReplica() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), original = row(scope: s), url = try temp()
        await fixture.seed(original, scope: s)
        let cache = try cache(url, fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        let receipt = try await cache.save(draft(original, 13), completeness: .complete, session: lease)
        try executeSyntheticSQL("CREATE TRIGGER synthetic_ack_failure BEFORE DELETE ON pending_groups BEGIN SELECT RAISE(ABORT,'synthetic'); END;", at: url)
        do { _ = try await cache.synchronize(session: lease); XCTFail("Expected local atomic failure") } catch {}
        let stillPending = try await pending(cache, original.id, lease)
        XCTAssertEqual(stillPending.revision, receipt.revision); XCTAssertEqual(stillPending.state, .reconciling)
        let replica = try await cache.cachedRecord(id: original.id, session: lease)
        guard case .hit(let old) = replica else { XCTFail("Old replica was not retained"); return }
        XCTAssertEqual(old.snapshot, original)
        try executeSyntheticSQL("DROP TRIGGER synthetic_ack_failure;", at: url)
        _ = try await cache.synchronize(session: lease)
        let saved = try await confirmed(cache, original.id, lease)
        XCTAssertEqual(saved.fields["count"], .integer(13))
        let requests = await fixture.requestLog()
        XCTAssertEqual(requests.count, 1)
    }

    func testExistingV2ReplicaMigratesRetainingItsRecords() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), original = row(scope: s), url = try temp()
        var initial: CloudKitCache? = try cache(url, fixture)
        let lease = try await initial!.activate(expected:s)
        await fixture.seed(original, scope: s)
        _ = try await initial!.refresh(id: original.id, session: lease)
        await initial!.deactivate(); initial = nil
        // Recreate the previous local format in this disposable fixture.
        try executeSyntheticSQL("DROP TABLE pending_members; DROP TABLE pending_groups; PRAGMA user_version=2;", at: url)
        let migrated = try cache(url, fixture), next = try await migrated.activate(expected: s)
        let preserved = try await confirmed(migrated, original.id, next)
        XCTAssertEqual(preserved, original)
        _ = try await migrated.save(draft(original, 0), completeness: .complete, session: next)
        let pendingRow = try await pending(migrated, original.id, next)
        XCTAssertEqual(pendingRow.draft.fields["count"], .integer(0))
    }

    func testRetryLimitStopsConditionalResends() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        _ = try await cache.save(draft(original, 6), completeness: .complete, session: lease)
        for _ in 0..<CloudKitCache.maximumSendAttempts {
            await fixture.setBehavior(.failBeforeCommit)
            let result = try await cache.synchronize(session: lease)
            XCTAssertEqual(result.outcome, .deferred)
        }
        let stopped = try await cache.synchronize(session: lease)
        XCTAssertEqual(stopped.outcome, .conflicts)
        let conflict = try await pending(cache, original.id, lease)
        XCTAssertEqual(conflict.state, .conflict(.retryLimit))
        let log = await fixture.requestLog()
        XCTAssertEqual(log.count, CloudKitCache.maximumSendAttempts)
    }

    func testExplicitAutomaticOptInDispatchesOneWorker() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        _ = try await cache.save(draft(original, 12), completeness: .complete, session: lease)
        let before = await fixture.requestLog()
        XCTAssertTrue(before.isEmpty)
        let stream = try await cache.events(session: lease)
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        await fixture.setBehavior(.holdAfterCommit)
        try await cache.setAutomaticSynchronization(true, session: lease)
        await fixture.waitForSend()
        let status = try await cache.localWriteStatus(session: lease)
        XCTAssertTrue(status.synchronizing)
        await fixture.releaseSend()
        for _ in 0..<4 {
            let state = try await cache.localWriteStatus(session: lease)
            if state.pendingRecords == 0, !state.synchronizing { break }
            _ = await iterator.next()
        }
        let done = try await cache.localWriteStatus(session: lease)
        XCTAssertEqual(done.pendingRecords, 0); XCTAssertFalse(done.synchronizing)
        let requests = await fixture.requestLog()
        XCTAssertEqual(requests.count, 1)
        try await cache.setAutomaticSynchronization(false, session: lease)
    }

    func testCancelAfterPossibleCommitReconcilesWithoutDuplicate() async throws {
        let s = try scope(), fixture = WriteFixture(scope: s), original = row(scope: s)
        await fixture.seed(original, scope: s)
        let cache = try cache(temp(), fixture), lease = try await cache.activate(expected: s)
        _ = try await cache.refresh(id: original.id, session: lease)
        _ = try await cache.save(draft(original, 11), completeness: .complete, session: lease)
        await fixture.setBehavior(.holdAfterCommit)
        let running = Task { try await cache.synchronize(session: lease) }
        await fixture.waitForSend(); running.cancel(); await fixture.releaseSend()
        do { _ = try await running.value; XCTFail("Cancelled response applied") } catch {}
        let again = try await cache.activate(expected: s)
        let uncertain = try await pending(cache, original.id, again)
        XCTAssertEqual(uncertain.state, .reconciling)
        _ = try await cache.synchronize(session: again)
        let final = try await confirmed(cache, original.id, again)
        XCTAssertEqual(final.fields["count"], .integer(11))
        let log = await fixture.requestLog()
        XCTAssertEqual(log.count, 1)
    }

    func testNativeMaterializationNoFabricatedServerTag() throws {
        let s = try scope(), original = row(scope: s)
        let draft = draft(original, 0)
        let request = RecordSaveRequest(revision: UUID(), draft: draft, base: .confirmedAbsent)
        let record = try NativeCloudKitWriteBackend.materialize(request, scope: s)
        XCTAssertEqual(RecordID(record.recordID), original.id)
        XCTAssertNil(record.recordChangeTag)
        XCTAssertEqual((record["count"] as? NSNumber)?.int64Value, 0)
        let unsupported = RecordSaveRequest(revision: UUID(), draft: draft, base: .existing(original))
        XCTAssertThrowsError(try NativeCloudKitWriteBackend.materialize(unsupported, scope: s))
    }
}
