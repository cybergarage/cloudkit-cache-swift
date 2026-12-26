// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Darwin
import Foundation
import XCTest
@testable import CloudKitCache

private actor FakeBackend: CloudRecordBackend {
    enum Failure: Error { case unavailable }
    var scope: CacheScope
    var next: BackendRecord?
    var unavailable = false
    var hold = false
    var waiting: CheckedContinuation<Void, Never>?
    var observed: CheckedContinuation<Void, Never>?
    var fetchCount = 0

    init(scope: CacheScope) { self.scope = scope }
    func setScope(_ value: CacheScope) { scope = value }
    func setUnavailable(_ value: Bool) { unavailable = value }
    func setResponse(_ value: BackendRecord?) { next = value }
    func suspendFetch() { hold = true }
    func waitForFetch() async {
        if waiting != nil { return }
        await withCheckedContinuation { observed = $0 }
    }
    func releaseFetch() { hold = false; waiting?.resume(); waiting = nil }
    func verifiedScope() async throws -> CacheScope {
        if unavailable { throw Failure.unavailable }
        return scope
    }
    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        fetchCount += 1
        let response = next
        if hold {
            await withCheckedContinuation {
                waiting = $0
                observed?.resume()
                observed = nil
            }
        }
        guard let response else { throw Failure.unavailable }
        return response
    }
}

@MainActor
final class CloudKitCacheTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 123_456)
    private func scope(_ account: String = "synthetic-a", environment: CloudEnvironment = .development,
                       container: String = "iCloud.example.cache", zone: String = "SyntheticZone",
                       owner: String = "SyntheticOwner") throws -> CacheScope {
        try CacheScope(container: container, environment: environment, accountRecordName: account,
                       zoneName: zone, zoneOwnerName: owner)
    }
    private func record(_ name: String, scope: CacheScope, type: String = "Example",
                        fields: [String: RecordValue] = ["count": .integer(0)]) -> RecordSnapshot {
        .init(id: .init(recordName: name, zoneName: scope.zoneName, zoneOwnerName: scope.zoneOwnerName),
              recordType: type, changeTag: "tag-1", fields: fields)
    }
    private func confirmed(_ record: RecordSnapshot) -> ConfirmedRecord {
        .init(snapshot: record, completeness: .complete)
    }
    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitCacheSynthetic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("cache.sqlite")
    }
    private func expect(_ expected: CacheError, _ operation: () async throws -> Void) async {
        do { try await operation(); XCTFail("Expected \(expected)") }
        catch { XCTAssertEqual(error as? CacheError, expected) }
    }

    func testPersistenceFreshnessZeroAndMissing() async throws {
        let s = try scope(), url = try temp(), backend = FakeBackend(scope: s)
        let first = try CloudKitCache(fileURL: url, backend: backend, clock: { Date(timeIntervalSince1970: 123_456) })
        let lease = try await first.activate(expected: s)
        let a = record("one", scope: s, fields: ["count": .integer(0), "name": .string(""), "bytes": .data(Data())])
        try await first.applyCommittedChanges(saved: [confirmed(a)], deleted: [], session: lease)
        let local = try await first.cachedRecord(id: a.id, session: lease)
        XCTAssertEqual(local, .hit(.init(snapshot: a, verifiedAt: now)))
        let noValue = try await first.cachedRecord(id: record("missing", scope: s).id, session: lease)
        XCTAssertEqual(noValue, .miss)
        await first.deactivate()
        let reopened = try CloudKitCache(fileURL: url, backend: backend, maxAge: 10,
                                         clock: { Date(timeIntervalSince1970: 123_467) })
        await expect(.unverifiedScope) { _ = try await reopened.cachedRecord(id: a.id, session: lease) }
        let newLease = try await reopened.activate(expected: s)
        let stale = try await reopened.cachedRecord(id: a.id, session: newLease)
        XCTAssertEqual(stale, .stale(.init(snapshot: a, verifiedAt: now)))
        XCTAssertNil(a.fields["unrecorded"])
    }

    func testScopeNamespaceIsolationAndRevocation() async throws {
        let s = try scope(), backend = FakeBackend(scope: s)
        let cache = try CloudKitCache(fileURL: temp(), backend: backend)
        let lease = try await cache.activate(expected: s)
        let row = record("same-id", scope: s)
        try await cache.applyCommittedChanges(saved: [confirmed(row)], deleted: [], session: lease)
        let variants = [
            try scope("synthetic-b"),
            try scope(environment: .production),
            try scope(container: "iCloud.example.alternative"),
            try scope(zone: "OtherZone"),
            try scope(owner: "OtherOwner")
        ]
        for other in variants {
            await backend.setScope(other)
            let otherLease = try await cache.activate(expected: other)
            await expect(.unverifiedScope) { _ = try await cache.cachedRecord(id: row.id, session: lease) }
            let otherID = record("same-id", scope: other).id
            let absent = try await cache.cachedRecord(id: otherID, session: otherLease)
            XCTAssertEqual(absent, .miss)
        }
        await backend.setScope(s)
        let restored = try await cache.activate(expected: s)
        guard case .hit(let saved) = try await cache.cachedRecord(id: row.id, session: restored) else {
            XCTFail("Missing same-scope record"); return
        }
        XCTAssertEqual(saved.snapshot, row)
        let mismatched = try scope("wrong")
        await expect(.unverifiedScope) { _ = try await cache.activate(expected: mismatched) }
        await expect(.unverifiedScope) { _ = try await cache.cachedRecord(id: row.id, session: restored) }
    }

    func testColdUnverifiedAccountDoesNotShowPersistedRecords() async throws {
        let s = try scope(), backend = FakeBackend(scope: s)
        let url = try temp()
        let cache = try CloudKitCache(fileURL: url, backend: backend)
        let lease = try await cache.activate(expected: s), row = record("one", scope: s)
        try await cache.applyCommittedChanges(saved: [confirmed(row)], deleted: [], session: lease)
        await cache.deactivate()
        await backend.setUnavailable(true)
        let reopened = try CloudKitCache(fileURL: url, backend: backend)
        do { _ = try await reopened.activate(expected: s); XCTFail("Expected failure") } catch {}
        await expect(.unverifiedScope) { _ = try await reopened.cachedRecord(id: row.id, session: lease) }
    }

    func testExactTypePaginationAndBoundedBatch() async throws {
        let s = try scope(), backend = FakeBackend(scope: s)
        let cache = try CloudKitCache(fileURL: temp(), backend: backend)
        let lease = try await cache.activate(expected: s)
        let rows = [record("a", scope: s), record("b", scope: s), record("c", scope: s, type: "Other")]
        try await cache.applyCommittedChanges(saved: rows.map(confirmed), deleted: [], session: lease)
        let page1 = try await cache.cachedRecords(ofType: "Example", limit: 1, session: lease)
        let page2 = try await cache.cachedRecords(ofType: "Example", after: "a", limit: 1, session: lease)
        XCTAssertEqual(page1.count, 1); XCTAssertEqual(page2.count, 1)
        guard case .hit(let a) = page1.first, case .hit(let b) = page2.first else { XCTFail("Expected hits"); return }
        XCTAssertEqual(a.snapshot.id.recordName, "a"); XCTAssertEqual(b.snapshot.id.recordName, "b")
        await expect(.limitExceeded) { _ = try await cache.cachedRecords(ofType: "Example", limit: 101, session: lease) }
        let excessive = (0..<101).map { confirmed(record("id-\($0)", scope: s)) }
        await expect(.limitExceeded) { try await cache.applyCommittedChanges(saved: excessive, deleted: [], session: lease) }
    }

    func testAtomicRollbackPartialOversizeAndDuplicate() async throws {
        let s = try scope(), backend = FakeBackend(scope: s)
        let cache = try CloudKitCache(fileURL: temp(), backend: backend)
        let lease = try await cache.activate(expected: s)
        let a = record("a", scope: s), big = record("big", scope: s, fields: ["blob": .data(Data(repeating: 1, count: 1_048_576))])
        let initial = record("keep", scope: s)
        try await cache.applyCommittedChanges(saved: [confirmed(initial)], deleted: [], session: lease)
        await expect(.incompleteRecord) {
            try await cache.applyCommittedChanges(saved: [confirmed(a), .init(snapshot: big, completeness: .unknown)], deleted: [initial.id], session: lease)
        }
        await expect(.limitExceeded) {
            try await cache.applyCommittedChanges(saved: [confirmed(a), confirmed(big)], deleted: [initial.id], session: lease)
        }
        await expect(.duplicateIdentifier) {
            try await cache.applyCommittedChanges(saved: [confirmed(a)], deleted: [a.id], session: lease)
        }
        let rolledBack = try await cache.cachedRecord(id: a.id, session: lease)
        XCTAssertEqual(rolledBack, .miss)
        guard case .hit(let kept) = try await cache.cachedRecord(id: initial.id, session: lease) else { XCTFail("Lost committed cache"); return }
        XCTAssertEqual(kept.snapshot, initial)
    }

    func testRefreshAuthoritativeDeletionAndWrongID() async throws {
        let s = try scope(), backend = FakeBackend(scope: s)
        let cache = try CloudKitCache(fileURL: temp(), backend: backend)
        let lease = try await cache.activate(expected: s)
        let a = record("a", scope: s), b = record("b", scope: s)
        await backend.setResponse(.record(confirmed(a)))
        guard case .record(let value) = try await cache.refresh(id: a.id, session: lease) else { XCTFail("Expected cache row"); return }
        XCTAssertEqual(value.snapshot, a)
        await backend.setResponse(.confirmedMissing(b.id))
        await expect(.invalidRecord) { _ = try await cache.refresh(id: a.id, session: lease) }
        await backend.setResponse(.record(.init(snapshot: a, completeness: .partial)))
        await expect(.incompleteRecord) { _ = try await cache.refresh(id: a.id, session: lease) }
        guard case .hit = try await cache.cachedRecord(id: a.id, session: lease) else { XCTFail("Lost row"); return }
        await backend.setResponse(.confirmedMissing(a.id))
        let removed = try await cache.refresh(id: a.id, session: lease)
        let absent = try await cache.cachedRecord(id: a.id, session: lease)
        XCTAssertEqual(removed, .confirmedMissing); XCTAssertEqual(absent, .miss)
    }

    func testDelayedResponseCannotCrossAccountOrInvalidation() async throws {
        let s = try scope(), other = try scope("new"), backend = FakeBackend(scope: s)
        let cache = try CloudKitCache(fileURL: temp(), backend: backend)
        let lease = try await cache.activate(expected: s), a = record("a", scope: s)
        await backend.setResponse(.record(confirmed(a)))
        await backend.suspendFetch()
        let task = Task { try await cache.refresh(id: a.id, session: lease) }
        await backend.waitForFetch()
        await expect(.refreshInProgress) { try await cache.applyCommittedChanges(saved: [confirmed(a)], deleted: [], session: lease) }
        await backend.setScope(other)
        let newLease = try await cache.activate(expected: other)
        await backend.releaseFetch()
        do { _ = try await task.value; XCTFail("Old account response accepted") } catch {}
        let absent = try await cache.cachedRecord(id: a.id, session: newLease)
        XCTAssertEqual(absent, .miss)
        await backend.setScope(s)
        let again = try await cache.activate(expected: s)
        let oldAbsent = try await cache.cachedRecord(id: a.id, session: again)
        XCTAssertEqual(oldAbsent, .miss)
        await backend.setResponse(.record(confirmed(a))); await backend.suspendFetch()
        let pending = Task { try await cache.refresh(id: a.id, session: again) }
        await backend.waitForFetch()
        try await cache.invalidate(session: again)
        await backend.releaseFetch()
        do { _ = try await pending.value; XCTFail("Invalidated response accepted") } catch {}
        let clean = try await cache.activate(expected: s)
        let final = try await cache.cachedRecord(id: a.id, session: clean)
        XCTAssertEqual(final, .miss)
    }

    func testCancellationAndFailureDoNotApplyOrErase() async throws {
        let s = try scope(), backend = FakeBackend(scope: s)
        let cache = try CloudKitCache(fileURL: temp(), backend: backend)
        let lease = try await cache.activate(expected: s), a = record("a", scope: s)
        try await cache.applyCommittedChanges(saved: [confirmed(a)], deleted: [], session: lease)
        await backend.setResponse(nil)
        do { _ = try await cache.refresh(id: a.id, session: lease); XCTFail("Expected transport failure") } catch {}
        guard case .stale = try await cache.cachedRecord(id: a.id, session: lease) else { XCTFail("Transport error did not keep stale row"); return }
        await backend.setResponse(.confirmedMissing(a.id)); await backend.suspendFetch()
        let pending = Task { try await cache.refresh(id: a.id, session: lease) }
        await backend.waitForFetch(); pending.cancel(); await backend.releaseFetch()
        do { _ = try await pending.value; XCTFail("Cancelled response accepted") } catch {}
        let again = try await cache.activate(expected: s)
        guard case .hit = try await cache.cachedRecord(id: a.id, session: again) else { XCTFail("Cancelled response erased row"); return }
    }

    func testRejectsSymlinkAndCorruptionWithoutDeletion() async throws {
        let s = try scope(), backend = FakeBackend(scope: s)
        let url = try temp(), target = url.deletingLastPathComponent().appendingPathComponent("unrelated")
        let original = Data("synthetic only".utf8)
        try original.write(to: target)
        chmod(target.path, 0o600)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertThrowsError(try CloudKitCache(fileURL: url, backend: backend)) { XCTAssertEqual($0 as? CacheError, .insecureFile) }
        XCTAssertEqual(try Data(contentsOf: target), original)
        try FileManager.default.removeItem(at: url)
        try original.write(to: url); chmod(url.path, 0o600)
        XCTAssertThrowsError(try CloudKitCache(fileURL: url, backend: backend))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testInsecurePermissionsHardlinkAndForeignFormatAreUnchanged() throws {
        let s = try scope(), backend = FakeBackend(scope: s)
        let url = try temp(), target = url.deletingLastPathComponent().appendingPathComponent("foreign")
        let original = Data("synthetic".utf8)
        try original.write(to: target); chmod(target.path, 0o600)
        XCTAssertEqual(link(target.path, url.path), 0)
        XCTAssertThrowsError(try CloudKitCache(fileURL: url, backend: backend)) { XCTAssertEqual($0 as? CacheError, .insecureFile) }
        XCTAssertEqual(try Data(contentsOf: target), original)
        try FileManager.default.removeItem(at: url)
        var header = Data("SQLite format 3\0".utf8)
        header.append(Data(repeating: 0, count: 84))
        try header.write(to: url); chmod(url.path, 0o644)
        XCTAssertThrowsError(try CloudKitCache(fileURL: url, backend: backend)) { XCTAssertEqual($0 as? CacheError, .insecureFile) }
        chmod(url.path, 0o600)
        XCTAssertThrowsError(try CloudKitCache(fileURL: url, backend: backend)) { XCTAssertEqual($0 as? CacheError, .incompatibleStore) }
        XCTAssertEqual(try Data(contentsOf: url), header)
    }

    func testCloudKitConversionRequiresCompletenessAndRejectsAssets() throws {
        let s = try scope()
        let row = CKRecord(recordType: "Example", recordID: record("a", scope: s).id.cloudKitID)
        row["count"] = NSNumber(value: Int64(0))
        row["title"] = "Sample" as NSString
        let snapshot = try RecordSnapshot(cloudKitRecord: row, completeness: .complete)
        XCTAssertEqual(snapshot.fields["count"], .integer(0))
        XCTAssertEqual(snapshot.fields["title"], .string("Sample"))
        XCTAssertThrowsError(try RecordSnapshot(cloudKitRecord: row, completeness: .partial))
        XCTAssertThrowsError(try RecordSnapshot(cloudKitRecord: row, completeness: .unknown))
        let assetFile = try temp()
        try Data([0]).write(to: assetFile)
        row["attachment"] = CKAsset(fileURL: assetFile)
        XCTAssertThrowsError(try RecordSnapshot(cloudKitRecord: row, completeness: .complete)) {
            XCTAssertEqual($0 as? CacheError, .unsupportedField("attachment"))
        }
    }

    func testUnicodeIdentityUsesExactBytes() throws {
        let a = try scope("a\u{0301}"), b = try scope("\u{00e1}")
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a.storageKey, b.storageKey)
        XCTAssertNotEqual(record("a\u{0301}", scope: a).id, record("\u{00e1}", scope: a).id)
    }
}
