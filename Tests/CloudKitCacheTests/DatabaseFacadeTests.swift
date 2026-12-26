// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation
import XCTest
@testable import CloudKitCache

// The public protocol is compiler-checked against native CKDatabase and the facade.

private actor FacadeFixture: CloudWriteBackend {
    enum Failure: Error { case offline, lostReply }
    var scope: CacheScope
    var remote: [RecordID: RecordSnapshot] = [:]
    var online = true
    var failAfterCommit = false
    var calls = 0
    var saves = 0
    init(scope: CacheScope) { self.scope = scope }
    func seed(_ record: RecordSnapshot) { remote[record.id] = record }
    func setOnline(_ online: Bool) { self.online = online }
    func loseReply() { failAfterCommit = true }
    func setScope(_ value: CacheScope) { scope = value }
    func counters() -> [Int] { [calls, saves] }
    func verifiedScope() async throws -> CacheScope { scope }
    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        calls += 1
        guard online, scope == self.scope else { throw Failure.offline }
        if let record = remote[id] { return .record(.init(snapshot: record, completeness: .complete)) }
        return .confirmedMissing(id)
    }
    func saveRecord(_ request: RecordSaveRequest, scope: CacheScope) async throws -> ConfirmedRecord {
        guard online, scope == self.scope else { throw Failure.offline }
        let value = request.draft
        switch request.base {
        case .existing(let base): guard remote[value.id]?.changeTag == base.changeTag else { throw WriteBackendFailure.conflict }
        case .confirmedAbsent: guard remote[value.id] == nil else { throw WriteBackendFailure.conflict }
        }
        saves += 1
        // A synthetic tag in the fake backend is NOT genuine archived CloudKit
        // metadata. Strict SDK facade must refuse to fabricate such a record.
        let saved = RecordSnapshot(id: value.id, recordType: value.recordType, changeTag: "fake-\(saves)", fields: value.fields)
        remote[value.id] = saved
        if failAfterCommit { failAfterCommit = false; throw Failure.lostReply }
        return .init(snapshot: saved, completeness: .complete)
    }
}

@MainActor
final class DatabaseFacadeTests: XCTestCase {
    private func scope(_ account: String = "synthetic-user") throws -> CacheScope {
        try .init(container: "iCloud.example.facade", environment: .development, accountRecordName: account,
                  zoneName: "ExampleZone", zoneOwnerName: "ExampleOwner")
    }
    private func record(_ name: String = "row", scope: CacheScope, count: Int64 = 0) -> RecordSnapshot {
        .init(id: .init(recordName: name, zoneName: scope.zoneName, zoneOwnerName: scope.zoneOwnerName),
              recordType: "Example", changeTag: "synthetic-base", fields: ["count": .integer(count)])
    }
    private func make(_ seed: RecordSnapshot?, scope: CacheScope, mode: CloudKitCacheDatabaseMode) async throws ->
        (CloudKitCacheDatabase, CloudKitCache, CacheSession, FacadeFixture) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitCacheFacadeSynthetic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let fixture = FacadeFixture(scope: scope)
        if let seed { await fixture.seed(seed) }
        let cache = try CloudKitCache(fileURL: dir.appendingPathComponent("store.sqlite"), backend: fixture, writeMode: .enabled)
        let session = try await cache.activate(expected: scope)
        if let seed { _ = try await cache.refresh(id: seed.id, session: session) }
        return (.init(cache: cache, session: session, mode: mode), cache, session, fixture)
    }
    private func expect(_ expected: CacheError, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected \(expected)") }
        catch { XCTAssertEqual(error as? CacheError, expected) }
    }
    private func count(_ record: CKRecord) -> Int64? { (record["count"] as? NSNumber)?.int64Value }

    /// This SDK-style call site only needs an injected database conforming to
    /// the shape. No domain snapshot conversion and no native SDK operation
    /// is executed in tests.
    private func callSite(_ database: any CloudKitDatabaseProtocol, id: CKRecord.ID) async throws -> CKRecord {
        let row = try await database.record(for: id)
        row["count"] = NSNumber(value: Int64(7))
        let result = try await database.modifyRecords(saving: [row], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
        guard let outcome = result.saveResults[id] else { throw CacheError.invalidRecord }
        return try outcome.get()
    }

    func testLocalFirstSDKShapeOfflineReadSaveAndStaleWitness() async throws {
        let s = try scope(), original = record(scope: s)
        let (db, _, _, fixture) = try await make(original, scope: s, mode: .localFirst)
        let old = try await db.record(for: original.id.cloudKitID)
        XCTAssertNil(old.recordChangeTag); XCTAssertEqual(count(old), 0)
        XCTAssertNil(old["absent"])
        await fixture.setOnline(false)
        let saved = try await callSite(db, id: original.id.cloudKitID)
        XCTAssertEqual(count(saved), 7); XCTAssertNil(saved.recordChangeTag)
        XCTAssertEqual(RecordID(saved.recordID), original.id)
        guard case .pending(_, .queued) = try await db.syncStatus(for: original.id.cloudKitID) else {
            XCTFail("Local acceptance masqueraded as confirmed"); return
        }
        // A different previously issued mutable copy cannot overwrite B.
        old["count"] = NSNumber(value: 999)
        await expect(.staleLocalRevision) { _ = try await db.save(old) }
        saved["count"] = NSNumber(value: Int64(8))
        let newer = try await db.save(saved)
        XCTAssertEqual(count(newer), 8)
        let batch = try await db.records(for: [original.id.cloudKitID], desiredKeys: nil)
        XCTAssertEqual(count(try XCTUnwrap(batch[original.id.cloudKitID]).get()), 8)
        let counts = await fixture.counters()
        XCTAssertEqual(counts[1], 0) // no native send on local acceptance
    }

    func testCacheMissNotRemoteAbsenceAndExplicitCreationProof() async throws {
        let s = try scope(), unknown = record("new", scope: s)
        let (db, _, _, fixture) = try await make(nil, scope: s, mode: .localFirst)
        await expect(.cacheMiss) { _ = try await db.fetch(withRecordID: unknown.id.cloudKitID) }
        let new = CKRecord(recordType: unknown.recordType, recordID: unknown.id.cloudKitID)
        new["count"] = NSNumber(value: 0)
        await expect(.unverifiedWriteBase) { _ = try await db.save(new) }
        do { _ = try await db.refreshRecord(for: unknown.id.cloudKitID); XCTFail("Expected remote unknownItem") }
        catch { XCTAssertEqual((error as NSError).domain, CKErrorDomain); XCTAssertEqual((error as NSError).code, CKError.Code.unknownItem.rawValue) }
        let accepted = try await db.save(new)
        XCTAssertNil(accepted.recordChangeTag); XCTAssertEqual(count(accepted), 0)
        let before = await fixture.counters()
        XCTAssertEqual(before[1], 0)
        let synced = try await db.synchronize()
        XCTAssertEqual(synced.acknowledged, 1)
        let after = await fixture.counters()
        XCTAssertEqual(after[1], 1)
    }

    func testUnsupportedOptionsFailBeforeAnyFetchOrQueue() async throws {
        let s = try scope(), original = record(scope: s)
        let (db, _, _, fixture) = try await make(original, scope: s, mode: .localFirst)
        let id = original.id.cloudKitID, row = try await db.record(for: id)
        let before = await fixture.counters()
        await expect(.notImplemented) { _ = try await db.records(for: [id], desiredKeys: []) }
        await expect(.notImplemented) { _ = try await db.modifyRecords(saving: [row, row], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true) }
        await expect(.notImplemented) { _ = try await db.modifyRecords(saving: [row], deleting: [id], savePolicy: .ifServerRecordUnchanged, atomically: true) }
        await expect(.notImplemented) { _ = try await db.modifyRecords(saving: [row], deleting: [], savePolicy: .allKeys, atomically: true) }
        await expect(.notImplemented) { _ = try await db.modifyRecords(saving: [row], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false) }
        await expect(.notImplemented) { _ = try await db.deleteRecord(withID: id) }
        let zone = CKRecordZone(zoneID: id.zoneID), query = CKQuery(recordType: "Example", predicate: NSPredicate(value: true))
        await expect(.notImplemented) { _ = try await db.records(matching: query, inZoneWith: zone.zoneID) }
        await expect(.notImplemented) { _ = try await db.recordZoneChanges(inZoneWith: zone.zoneID, since: nil) }
        await expect(.notImplemented) { _ = try await db.recordZone(for: zone.zoneID) }
        await expect(.notImplemented) { _ = try await db.save(zone) }
        await expect(.notImplemented) { _ = try await db.deleteRecordZone(withID: zone.zoneID) }
        let subscription = CKRecordZoneSubscription(zoneID: zone.zoneID, subscriptionID: "synthetic")
        await expect(.notImplemented) { _ = try await db.subscription(for: subscription.subscriptionID) }
        await expect(.notImplemented) { _ = try await db.save(subscription) }
        await expect(.notImplemented) { _ = try await db.deleteSubscription(withID: subscription.subscriptionID) }
        let after = await fixture.counters()
        XCTAssertEqual(after, before)
        let status = try await db.syncStatus()
        XCTAssertEqual(status.pendingRecords, 0)
    }

    func testRemoteConfirmedNeverFabricatesSystemFieldsOrQueuesUnknownOutcome() async throws {
        let s = try scope(), original = record(scope: s), unknown = record("new", scope: s)
        let (strict, cache, lease, fixture) = try await make(original, scope: s, mode: .remoteConfirmed)
        // Fake tag is not a genuinely archived server system field.
        await expect(.unverifiableSystemFields) { _ = try await strict.record(for: original.id.cloudKitID) }
        do { _ = try await strict.record(for: unknown.id.cloudKitID); XCTFail("Expected missing") }
        catch { XCTAssertEqual((error as NSError).domain, CKErrorDomain); XCTAssertEqual((error as NSError).code, CKError.Code.unknownItem.rawValue) }
        let new = CKRecord(recordType: unknown.recordType, recordID: unknown.id.cloudKitID)
        new["count"] = NSNumber(value: 1)
        await fixture.loseReply()
        do { _ = try await strict.save(new); XCTFail("Unknown server result must throw") } catch {}
        let status = try await strict.syncStatus()
        XCTAssertEqual(status.pendingRecords, 0)
        let local = try await cache.record(id: unknown.id, session: lease)
        XCTAssertEqual(local, .confirmed(.miss))
        let requests = await fixture.counters()
        XCTAssertEqual(requests[1], 1)
        // Strict read may see the synthetic committed value but cannot return
        // it as a real versioned CKRecord without real system metadata.
        await expect(.unverifiableSystemFields) { _ = try await strict.record(for: unknown.id.cloudKitID) }
        await expect(.notImplemented) { _ = try await strict.synchronize() }
    }

    func testStrictCoreReturnsOnlyServerConfirmedAndDoesNotBypassPending() async throws {
        let s = try scope(), original = record(scope: s)
        let (strict, cache, lease, fixture) = try await make(original, scope: s, mode: .remoteConfirmed)
        let draft = RecordDraft(id: original.id, recordType: original.recordType, fields: ["count": .integer(3)])
        let value = try await cache.saveRemoteConfirmed(draft, completeness: .complete,
                                                        expectation: .confirmed(changeTag: "synthetic-base"), session: lease)
        XCTAssertEqual(value.fields["count"], .integer(3)); XCTAssertEqual(value.changeTag, "fake-1")
        _ = try await cache.save(.init(id: original.id, recordType: original.recordType, fields: ["count": .integer(4)]),
                                 completeness: .complete, session: lease)
        await expect(.pendingWork) {
            _ = try await cache.saveRemoteConfirmed(draft, completeness: .complete, expectation: .confirmed(changeTag: "fake-1"), session: lease)
        }
        let counts = await fixture.counters()
        XCTAssertEqual(counts[1], 1)
        let status = try await strict.syncStatus()
        XCTAssertEqual(status.pendingRecords, 1)
    }

    func testUntrackedSDKRecordAndRevokedAccountCannotBypassWitness() async throws {
        let s = try scope(), original = record(scope: s)
        let (db, cache, _, fixture) = try await make(original, scope: s, mode: .localFirst)
        // Same ID but externally constructed nil-tag CKRecord is NOT a
        // complete witnessed existing value or a proved-absent create.
        let untracked = CKRecord(recordType: original.recordType, recordID: original.id.cloudKitID)
        untracked["count"] = NSNumber(value: 42)
        await expect(.unverifiedWriteBase) { _ = try await db.save(untracked) }
        let other = try scope("other")
        await fixture.setScope(other)
        _ = try await cache.activate(expected: other)
        await expect(.unverifiedScope) { _ = try await db.record(for: original.id.cloudKitID) }
        await expect(.unverifiedScope) { _ = try await db.records(for: [original.id.cloudKitID]) }
        let requests = await fixture.counters()
        XCTAssertEqual(requests[1], 0)
    }
}
