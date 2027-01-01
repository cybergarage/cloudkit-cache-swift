// SPDX-License-Identifier: Apache-2.0
import CSQLite
import Darwin
import Foundation
import XCTest
@testable import CloudKitStash

private actor DeltaBackend: ZoneDeltaBackend {
    enum Failure: Error { case badRequest, network }
    nonisolated let zoneTokenFormat: String
    private var scope: CacheScope
    private var replies: [(ZoneChangeToken?, Result<ZoneChangePage, any Error>)] = []
    private var requested: [ZoneChangeToken?] = []
    private var hold = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    init(scope: CacheScope, format: String = "synthetic.zone.v1") { self.scope = scope; zoneTokenFormat = format }
    func setScope(_ scope: CacheScope) { self.scope = scope }
    func enqueue(_ expected: ZoneChangeToken?, _ page: ZoneChangePage) { replies.append((expected, .success(page))) }
    func fail(_ expected: ZoneChangeToken?, _ error: any Error) { replies.append((expected, .failure(error))) }
    func requestedTokens() -> [ZoneChangeToken?] { requested }
    func suspendFetch() { hold = true }
    func waitForFetch() async {
        if waiting != nil { return }
        await withCheckedContinuation { observer = $0 }
    }
    func releaseFetch() { hold = false; waiting?.resume(); waiting = nil }

    func verifiedScope() async throws -> CacheScope { scope }
    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord { throw Failure.badRequest }
    func fetchZoneChanges(scope: CacheScope, since token: ZoneChangeToken?, limit: Int) async throws -> ZoneChangePage {
        guard scope == self.scope, !replies.isEmpty, replies[0].0 == token else { throw Failure.badRequest }
        let result = replies.removeFirst().1
        requested.append(token)
        if hold {
            await withCheckedContinuation { waiting = $0; observer?.resume(); observer = nil }
        }
        return try result.get()
    }
}

@MainActor
final class ZoneDeltaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 100)
    private func scope(_ account: String = "synthetic-account") throws -> CacheScope {
        try CacheScope(container: "iCloud.example.delta", environment: .development,
                       accountRecordName: account, zoneName: "ExampleZone", zoneOwnerName: "example-owner")
    }
    private func token(_ n: UInt8) throws -> ZoneChangeToken { try .init(data: Data([n])) }
    private func row(_ name: String, scope: CacheScope, value: Int64 = 0) -> RecordSnapshot {
        RecordSnapshot(id: RecordID(recordName: name, zoneName: scope.zoneName, zoneOwnerName: scope.zoneOwnerName),
                       recordType: "Example", changeTag: "synthetic-tag", fields: ["count": .integer(value)])
    }
    private func confirmed(_ row: RecordSnapshot) -> ConfirmedRecord { .init(snapshot: row, completeness: .complete) }
    private func page(_ rows: [RecordSnapshot], deleted: [RecordID] = [], token: ZoneChangeToken, more: Bool) -> ZoneChangePage {
        .init(modified: rows.map(confirmed), deleted: deleted, nextToken: token, moreComing: more)
    }
    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitStashDeltaSynthetic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("cache.sqlite")
    }
    private func cache(_ url: URL, _ backend: DeltaBackend, time: TimeInterval = 100) throws -> CloudKitStash {
        try CloudKitStash(fileURL: url, backend: backend, clock: { Date(timeIntervalSince1970: time) })
    }
    private func expect(_ expected: CacheError, _ operation: () async throws -> Void) async {
        do { try await operation(); XCTFail("Expected \(expected)") }
        catch { XCTAssertEqual(error as? CacheError, expected) }
    }
    private func assertSnapshot(_ cache: CloudKitStash, _ expected: RecordSnapshot, session: CacheSession, stale: Bool = false,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let found = try await cache.cachedRecord(id: expected.id, session: session)
        switch found {
        case .hit(let record): XCTAssertFalse(stale, file: file, line: line); XCTAssertEqual(record.snapshot, expected, file: file, line: line)
        case .stale(let record): XCTAssertTrue(stale, file: file, line: line); XCTAssertEqual(record.snapshot, expected, file: file, line: line)
        case .miss: XCTFail("Expected record", file: file, line: line)
        }
    }

    func testFullTraversalStagesAcrossReopenThenPublishesAtomically() async throws {
        let scope = try scope(), url = try temp(), backend = DeltaBackend(scope: scope)
        let first = try cache(url, backend)
        let lease = try await first.activate(expected: scope)
        let old = row("old", scope: scope), one = row("one", scope: scope), two = row("two", scope: scope)
        try await first.applyCommittedChanges(saved: [confirmed(old)], deleted: [], session: lease)
        let t1 = try token(1), t2 = try token(2)
        await backend.enqueue(nil, page([one], token: t1, more: true))
        let partial = try await first.refreshZone(session: lease, maxPages: 1)
        XCTAssertEqual(partial.outcome, .moreComing); XCTAssertEqual(partial.pagesApplied, 1)
        try await assertSnapshot(first, old, session: lease, stale: true)
        let staged = try await first.cachedRecord(id: one.id, session: lease)
        XCTAssertEqual(staged, .miss)
        await first.deactivate()

        let reopened = try cache(url, backend, time: 101)
        let next = try await reopened.activate(expected: scope)
        let status = try await reopened.zoneSyncStatus(session: next)
        XCTAssertEqual(status, .rebuilding(lastCompleteAt: nil))
        await backend.enqueue(t1, page([two], token: t2, more: false))
        let completed = try await reopened.refreshZone(session: next)
        XCTAssertEqual(completed.outcome, .complete)
        try await assertSnapshot(reopened, one, session: next)
        try await assertSnapshot(reopened, two, session: next)
        let removed = try await reopened.cachedRecord(id: old.id, session: next)
        XCTAssertEqual(removed, .miss)
        let requests = await backend.requestedTokens()
        XCTAssertEqual(requests, [nil, t1])
    }

    func testInitialPartialPreviewIsScopeBoundReadOnlyAndSurvivesReopen() async throws {
        let scope = try scope(), url = try temp(), backend = DeltaBackend(scope: scope)
        let first = try cache(url, backend)
        let lease = try await first.activate(expected: scope)
        let a = row("a", scope: scope, value: 0), b = row("b", scope: scope, value: 7)
        let c = row("c", scope: scope, value: 9)
        let t1 = try token(1), t2 = try token(2), t3 = try token(3), t4 = try token(4)
        let none = try await first.previewRecords(ofType: "Example", session: lease)
        XCTAssertTrue(none.isEmpty)
        await backend.enqueue(nil, page([a,b], token: t1, more: true))
        _ = try await first.refreshZone(session: lease, maxPages: 1)
        let firstPreview = try await first.previewRecords(ofType: "Example", limit: 1, session: lease)
        let secondPreview = try await first.previewRecords(ofType: "Example", after: "a", session: lease)
        let exact = try await first.previewRecord(id: a.id, session: lease)
        let missing = try await first.previewRecord(id: c.id, session: lease)
        let normal = try await first.cachedRecord(id: a.id, session: lease)
        let normalList = try await first.cachedRecords(ofType: "Example", session: lease)
        XCTAssertEqual(firstPreview, [a]); XCTAssertEqual(secondPreview, [b])
        XCTAssertEqual(exact, a); XCTAssertNil(missing)
        XCTAssertEqual(normal, .miss); XCTAssertTrue(normalList.isEmpty)
        let status = try await first.zoneSyncStatus(session: lease)
        XCTAssertEqual(status, .rebuilding(lastCompleteAt: nil))
        await first.deactivate()
        await expect(.unverifiedScope) { _ = try await first.previewRecord(id: a.id, session: lease) }

        // Reopen without any network page fetch. The verified scope still sees
        // exactly the durable provisional rows, never another account's rows.
        let second = try cache(url, backend)
        let next = try await second.activate(expected: scope)
        let reopened = try await second.previewRecords(ofType: "Example", session: next)
        XCTAssertEqual(reopened, [a,b])
        let otherScope = try self.scope("other-account")
        let other = try cache(url, DeltaBackend(scope: otherScope))
        let otherLease = try await other.activate(expected: otherScope)
        let otherRows = try await other.previewRecords(ofType: "Example", session: otherLease)
        XCTAssertTrue(otherRows.isEmpty)
        await expect(.unverifiedScope) { _ = try await other.previewRecords(ofType: "Example", session: next) }

        await backend.enqueue(t1, page([c], deleted: [b.id], token: t2, more: true))
        _ = try await second.refreshZone(session: next, maxPages: 1)
        let changed = try await second.previewRecords(ofType: "Example", session: next)
        XCTAssertEqual(changed, [a,c])
        let deleted = try await second.previewRecord(id: b.id, session: next)
        XCTAssertNil(deleted)
        await backend.fail(t2, ZoneDeltaFailure.tokenExpired)
        let expired = try await second.refreshZone(session: next)
        XCTAssertEqual(expired.outcome, .rebuildRequired)
        let afterExpiry = try await second.previewRecords(ofType: "Example", session: next)
        XCTAssertTrue(afterExpiry.isEmpty)
        await backend.enqueue(nil, page([b], token: t3, more: true))
        _ = try await second.refreshZone(session: next, maxPages: 1)
        await backend.enqueue(t3, page([c], token: t4, more: false))
        _ = try await second.refreshZone(session: next)
        let complete = try await second.previewRecords(ofType: "Example", session: next)
        XCTAssertEqual(complete, [b,c])
        try await assertSnapshot(second, b, session: next)
        let requests = await backend.requestedTokens()
        XCTAssertEqual(requests, [nil,t1,t2,nil,t3])
    }

    func testBoundedFullTraversalOverOneHundredRows() async throws {
        let scope = try scope(), backend = DeltaBackend(scope: scope)
        let cache = try cache(temp(), backend)
        let lease = try await cache.activate(expected: scope)
        let first = (0..<100).map { row(String(format: "row-%03d", $0), scope: scope) }
        let last = row("row-100", scope: scope)
        let t1 = try token(1), t2 = try token(2)
        await backend.enqueue(nil, page(first, token: t1, more: true))
        await backend.enqueue(t1, page([last], token: t2, more: false))
        _ = try await cache.refreshZone(session: lease, maxPages: 1)
        let stagedOnly = try await cache.cachedRecords(ofType: "Example", session: lease)
        XCTAssertTrue(stagedOnly.isEmpty)
        let complete = try await cache.refreshZone(session: lease, maxPages: 1)
        XCTAssertEqual(complete.outcome, .complete)
        let firstPage = try await cache.cachedRecords(ofType: "Example", session: lease)
        let secondPage = try await cache.cachedRecords(ofType: "Example", after: "row-099", session: lease)
        XCTAssertEqual(firstPage.count, 100)
        XCTAssertEqual(secondPage.count, 1)
        try await assertSnapshot(cache, last, session: lease)
    }

    func testIncrementalDeletionAndEmptyFinalPageRefreshUnchangedRows() async throws {
        let scope = try scope(), url = try temp(), backend = DeltaBackend(scope: scope)
        let initial = try cache(url, backend)
        let lease = try await initial.activate(expected: scope)
        let a = row("a", scope: scope), b = row("b", scope: scope), c = row("c", scope: scope)
        let changed = row("b", scope: scope, value: 7)
        let t1 = try token(1), t2 = try token(2), t3 = try token(3)
        await backend.enqueue(nil, page([a, b, c], token: t1, more: false))
        _ = try await initial.refreshZone(session: lease)
        await initial.deactivate()
        let fresh = try cache(url, backend, time: 500)
        let next = try await fresh.activate(expected: scope)
        try await assertSnapshot(fresh, c, session: next, stale: true)
        await backend.enqueue(t1, page([changed], deleted: [a.id], token: t2, more: true))
        await backend.enqueue(t2, page([], token: t3, more: false))
        _ = try await fresh.refreshZone(session: next, maxPages: 1)
        let missing = try await fresh.cachedRecord(id: a.id, session: next)
        XCTAssertEqual(missing, .miss)
        try await assertSnapshot(fresh, changed, session: next, stale: true)
        _ = try await fresh.refreshZone(session: next)
        try await assertSnapshot(fresh, changed, session: next)
        try await assertSnapshot(fresh, c, session: next)
        let state = try await fresh.zoneSyncStatus(session: next)
        XCTAssertEqual(state, .current(lastCompleteAt: Date(timeIntervalSince1970: 500)))
    }

    func testPageRollbackDoesNotAdvanceTokenOnOversizeOrPartial() async throws {
        let scope = try scope(), url = try temp(), backend = DeltaBackend(scope: scope)
        let first = try cache(url, backend)
        let lease = try await first.activate(expected: scope)
        let a = row("a", scope: scope), changed = row("a", scope: scope, value: 99), keep = row("keep", scope: scope)
        let t1 = try token(1), t2 = try token(2)
        await backend.enqueue(nil, page([a, keep], token: t1, more: false))
        _ = try await first.refreshZone(session: lease)
        let big = RecordSnapshot(id: row("big", scope: scope).id, recordType: "Example",
                                 fields: ["blob": .data(Data(repeating: 1, count: 1_048_576))])
        await backend.enqueue(t1, page([changed, big], deleted: [keep.id], token: t2, more: false))
        await expect(.limitExceeded) { _ = try await first.refreshZone(session: lease) }
        try await assertSnapshot(first, a, session: lease, stale: true)
        try await assertSnapshot(first, keep, session: lease, stale: true)
        await backend.enqueue(t1, .init(modified: [.init(snapshot: changed, completeness: .partial)],
                                        deleted: [keep.id], nextToken: t2, moreComing: false))
        await expect(.incompleteRecord) { _ = try await first.refreshZone(session: lease) }
        await first.deactivate()
        let reopened = try cache(url, backend)
        let next = try await reopened.activate(expected: scope)
        try await assertSnapshot(reopened, a, session: next, stale: true)
        await backend.enqueue(t1, page([changed], deleted: [keep.id], token: t2, more: false))
        _ = try await reopened.refreshZone(session: next)
        try await assertSnapshot(reopened, changed, session: next)
        let missing = try await reopened.cachedRecord(id: keep.id, session: next)
        XCTAssertEqual(missing, .miss)
        let tokens = await backend.requestedTokens()
        XCTAssertEqual(tokens, [nil, t1, t1, t1])
    }

    func testTokenExpiryRebuildAndUnavailableZoneNeverDeletePrematurely() async throws {
        let scope = try scope(), backend = DeltaBackend(scope: scope)
        let cache = try cache(temp(), backend)
        let lease = try await cache.activate(expected: scope)
        let old = row("old", scope: scope), staged = row("staged", scope: scope)
        let t1 = try token(1), t2 = try token(2), t3 = try token(3)
        await backend.enqueue(nil, page([old], token: t1, more: false))
        _ = try await cache.refreshZone(session: lease)
        await backend.fail(t1, ZoneDeltaFailure.tokenExpired)
        let expired = try await cache.refreshZone(session: lease)
        XCTAssertEqual(expired.outcome, .rebuildRequired)
        try await assertSnapshot(cache, old, session: lease, stale: true)
        await backend.enqueue(nil, page([staged], token: t2, more: true))
        await backend.fail(t2, DeltaBackend.Failure.network)
        do { _ = try await cache.refreshZone(session: lease); XCTFail("Expected failure") } catch {}
        try await assertSnapshot(cache, old, session: lease, stale: true)
        let hidden = try await cache.cachedRecord(id: staged.id, session: lease)
        XCTAssertEqual(hidden, .miss)
        let previous = try await cache.previewRecords(ofType: "Example", session: lease)
        XCTAssertEqual(previous, [old])
        let stagedPreview = try await cache.previewRecord(id: staged.id, session: lease)
        XCTAssertNil(stagedPreview)
        await backend.fail(t2, ZoneDeltaFailure.zoneUnavailable)
        let unavailable = try await cache.refreshZone(session: lease)
        XCTAssertEqual(unavailable.outcome, .zoneUnavailable)
        let status = try await cache.zoneSyncStatus(session: lease)
        XCTAssertEqual(status, .unavailable(lastCompleteAt: now))
        try await assertSnapshot(cache, old, session: lease, stale: true)
        // Successful authoritative empty full traversal is the first time
        // absence permits replacing the old published snapshot.
        await backend.enqueue(nil, page([], token: t3, more: false))
        _ = try await cache.refreshZone(session: lease)
        let missingOld = try await cache.cachedRecord(id: old.id, session: lease)
        let missingStaged = try await cache.cachedRecord(id: staged.id, session: lease)
        XCTAssertEqual(missingOld, .miss); XCTAssertEqual(missingStaged, .miss)
    }

    func testBoundsStalledTokenDuplicateAndFormatMismatch() async throws {
        let scope = try scope(), url = try temp(), backend = DeltaBackend(scope: scope)
        let cache = try cache(url, backend)
        let lease = try await cache.activate(expected: scope)
        let t1 = try token(1), t2 = try token(2), a = row("a", scope: scope), b = row("b", scope: scope)
        await expect(.limitExceeded) { _ = try await cache.refreshZone(session: lease, maxPages: 11) }
        await backend.enqueue(nil, page([a], token: t1, more: false))
        _ = try await cache.refreshZone(session: lease)
        await backend.enqueue(t1, page([], token: t1, more: true))
        await expect(.stalledPage) { _ = try await cache.refreshZone(session: lease) }
        await backend.enqueue(t1, page([a], deleted: [a.id], token: t2, more: false))
        await expect(.duplicateIdentifier) { _ = try await cache.refreshZone(session: lease) }
        await backend.enqueue(t1, page([a, b], token: t2, more: false))
        await expect(.limitExceeded) { _ = try await cache.refreshZone(session: lease, pageLimit: 1) }
        let foreign = RecordSnapshot(id: RecordID(recordName: "foreign", zoneName: "OtherZone", zoneOwnerName: scope.zoneOwnerName),
                                     recordType: "Example", fields: ["count": .integer(0)])
        await backend.enqueue(t1, page([foreign], token: t2, more: false))
        await expect(.invalidIdentifier) { _ = try await cache.refreshZone(session: lease) }
        await cache.deactivate()
        let replacement = DeltaBackend(scope: scope, format: "synthetic.zone.v2")
        let restored = try self.cache(url, replacement)
        let new = try await restored.activate(expected: scope)
        await expect(.tokenFormatMismatch) { _ = try await restored.refreshZone(session: new) }
        try await restored.requestFullReconciliation(session: new)
        await replacement.enqueue(nil, page([b], token: t2, more: false))
        _ = try await restored.refreshZone(session: new)
        try await assertSnapshot(restored, b, session: new)
        let missing = try await restored.cachedRecord(id: a.id, session: new)
        XCTAssertEqual(missing, .miss)
    }

    func testDirectCommittedChangesResetTokenWithoutLosingPublishedData() async throws {
        let scope = try scope(), backend = DeltaBackend(scope: scope)
        let cache = try cache(temp(), backend)
        let lease = try await cache.activate(expected: scope)
        let a = row("a", scope: scope), updated = row("a", scope: scope, value: 15), t1 = try token(1), t2 = try token(2)
        await backend.enqueue(nil, page([a], token: t1, more: false))
        _ = try await cache.refreshZone(session: lease)
        try await cache.applyCommittedChanges(saved: [confirmed(updated)], deleted: [], session: lease)
        try await assertSnapshot(cache, updated, session: lease, stale: true)
        await backend.enqueue(nil, page([updated], token: t2, more: false))
        _ = try await cache.refreshZone(session: lease)
        try await assertSnapshot(cache, updated, session: lease)
        let requests = await backend.requestedTokens()
        XCTAssertEqual(requests, [nil,nil])
    }

    func testCompetingCheckpointAndCancellationRejectLatePage() async throws {
        let scope = try scope(), url = try temp()
        let firstBackend = DeltaBackend(scope: scope), secondBackend = DeltaBackend(scope: scope)
        let first = try cache(url, firstBackend), second = try cache(url, secondBackend)
        let firstLease = try await first.activate(expected: scope), secondLease = try await second.activate(expected: scope)
        let stale = row("late", scope: scope), winner = row("winner", scope: scope), t1 = try token(1), t2 = try token(2)
        await firstBackend.enqueue(nil, page([stale], token: t1, more: false))
        await firstBackend.suspendFetch()
        let losing = Task { try await first.refreshZone(session: firstLease) }
        await firstBackend.waitForFetch()
        await secondBackend.enqueue(nil, page([winner], token: t2, more: false))
        _ = try await second.refreshZone(session: secondLease)
        await firstBackend.releaseFetch()
        await expect(.checkpointChanged) { _ = try await losing.value }
        try await assertSnapshot(first, winner, session: firstLease)
        let missing = try await first.cachedRecord(id: stale.id, session: firstLease)
        XCTAssertEqual(missing, .miss)
        await firstBackend.enqueue(t2, page([], deleted: [winner.id], token: t1, more: false))
        await firstBackend.suspendFetch()
        let cancelled = Task { try await first.refreshZone(session: firstLease) }
        await firstBackend.waitForFetch(); cancelled.cancel(); await firstBackend.releaseFetch()
        do { _ = try await cancelled.value; XCTFail("Cancelled page accepted") } catch {}
        let reopened = try cache(url, secondBackend)
        let next = try await reopened.activate(expected: scope)
        try await assertSnapshot(reopened, winner, session: next, stale: true)
        await secondBackend.enqueue(t2, page([], token: t2, more: false))
        _ = try await reopened.refreshZone(session: next)
        try await assertSnapshot(reopened, winner, session: next)
    }

    func testAccountSwitchClosesObserverAndDiscardsPendingDelta() async throws {
        let scope = try scope(), other = try self.scope("another"), backend = DeltaBackend(scope: scope)
        let cache = try cache(temp(), backend)
        let lease = try await cache.activate(expected: scope)
        let stream = try await cache.events(session: lease)
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial?.reason, .initial); XCTAssertEqual(initial?.status, .notSynced)
        let t1 = try token(1), a = row("a", scope: scope)
        await backend.enqueue(nil, page([a], token: t1, more: false))
        await backend.suspendFetch()
        let pending = Task { try await cache.refreshZone(session: lease) }
        await backend.waitForFetch()
        let hint = await iterator.next()
        XCTAssertEqual(hint?.status, .rebuilding(lastCompleteAt: nil))
        await backend.setScope(other)
        let otherLease = try await cache.activate(expected: other)
        let finished = await iterator.next()
        XCTAssertNil(finished)
        await backend.releaseFetch()
        do { _ = try await pending.value; XCTFail("Late old-account page accepted") } catch {}
        let absent = try await cache.cachedRecord(id: a.id, session: otherLease)
        XCTAssertEqual(absent, .miss)
        await backend.setScope(scope)
        let again = try await cache.activate(expected: scope)
        let oldAbsent = try await cache.cachedRecord(id: a.id, session: again)
        XCTAssertEqual(oldAbsent, .miss)
    }

    func testObserverReportsFinalCommitAndInvalidationClearsStageAndToken() async throws {
        let scope = try scope(), backend = DeltaBackend(scope: scope)
        let cache = try cache(temp(), backend)
        let lease = try await cache.activate(expected: scope)
        let stream = try await cache.events(session: lease)
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        let a = row("a", scope: scope), t1 = try token(1), t2 = try token(2)
        await backend.enqueue(nil, page([a], token: t1, more: false))
        _ = try await cache.refreshZone(session: lease)
        let event = await iterator.next()
        XCTAssertEqual(event?.reason, .recordsChanged); XCTAssertEqual(event?.status, .current(lastCompleteAt: now))
        try await cache.requestFullReconciliation(session: lease)
        await backend.enqueue(nil, page([a], token: t2, more: true))
        _ = try await cache.refreshZone(session: lease, maxPages: 1)
        try await cache.invalidate(session: lease)
        let new = try await cache.activate(expected: scope)
        let status = try await cache.zoneSyncStatus(session: new)
        XCTAssertEqual(status, .notSynced)
        let absent = try await cache.cachedRecord(id: a.id, session: new)
        XCTAssertEqual(absent, .miss)
        await backend.enqueue(nil, page([], token: t1, more: false))
        _ = try await cache.refreshZone(session: new)
        let final = try await cache.cachedRecord(id: a.id, session: new)
        XCTAssertEqual(final, .miss)
    }

    func testExistingV1LocalCacheMigratesWithoutLosingData() async throws {
        let scope = try scope(), url = try temp(), backend = DeltaBackend(scope: scope)
        let a = row("old", scope: scope)
        // Original on-disk v1 schema, populated with a synthetic record.
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY, mode_t(0o600))
        XCTAssertGreaterThanOrEqual(fd, 0); close(fd)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        guard let db else { XCTFail("Cannot open synthetic v1"); return }
        let payload = try JSONEncoder().encode(a).map { String(format: "%02x", $0) }.joined()
        let sql = """
            PRAGMA application_id=\(SQLiteStore.applicationID);
            PRAGMA user_version=1;
            CREATE TABLE records(scope TEXT NOT NULL,record_name TEXT NOT NULL,record_type TEXT NOT NULL,
                verified_at REAL NOT NULL,payload BLOB NOT NULL,PRIMARY KEY(scope,record_name)) WITHOUT ROWID;
            CREATE INDEX records_by_type ON records(scope,record_type,record_name);
            INSERT INTO records VALUES('\(scope.storageKey)','old','Example',100,x'\(payload)');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK); sqlite3_close(db)
        let cache = try cache(url, backend)
        let lease = try await cache.activate(expected: scope)
        try await assertSnapshot(cache, a, session: lease)
        let initial = try await cache.zoneSyncStatus(session: lease)
        XCTAssertEqual(initial, .notSynced)
        await backend.enqueue(nil, page([a], token: try token(1), more: false))
        _ = try await cache.refreshZone(session: lease)
        try await assertSnapshot(cache, a, session: lease)
    }
}
