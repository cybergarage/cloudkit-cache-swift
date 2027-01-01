# Getting started

## Offline example

Use the package product `CloudKitStash` in your Swift package or Xcode project. The following is an entirely synthetic example: no Apple Account or CloudKit connection is required. The backend contract requires verifying the actual signed container/account/zone in production, not returning a hardcoded identity.

```swift
import CloudKitStash
import Foundation

struct ExampleBackend: CloudRecordBackend {
    let scope: CacheScope
    let row: RecordSnapshot

    func verifiedScope() async throws -> CacheScope { scope } // synthetic fixture only

    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord {
        guard scope == self.scope, id == row.id else { throw CacheError.invalidScope }
        return .record(.init(snapshot: row, completeness: .complete))
    }
}

let scope = try CacheScope(
    container: "iCloud.example.cache",
    environment: .development,
    accountRecordName: "synthetic-account",
    zoneName: "ExampleZone",
    zoneOwnerName: "synthetic-owner"
)
let id = RecordID(recordName: "example-1", zoneName: scope.zoneName,
                  zoneOwnerName: scope.zoneOwnerName)
let row = RecordSnapshot(id: id, recordType: "Example", fields: ["count": .integer(0)])
let backend = ExampleBackend(scope: scope, row: row)

// Choose a new dedicated, app-owned, owner-only directory. Never point this
// package at an existing application database or shared directory.
let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("CloudKitStashExample-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
let cache = try CloudKitStash(fileURL: directory.appendingPathComponent("cache.sqlite"), backend: backend)
let session = try await cache.activate(expected: scope)
_ = try await cache.refresh(id: id, session: session)
let result = try await cache.cachedRecord(id: id, session: session)
```

## Native CloudKit and account changes

The native backend accepts a caller-supplied `CKContainer`, `CKRecordZone.ID` and verified CloudKit environment provider. The caller supplies its own signed entitlements and valid CloudKit schema; this library does not infer/create them. Verify the current account at launch before activating a cache namespace. On account-change notifications, sign-out, zone or environment change, immediately hide previous cloud content and call `await cache.deactivate()`; obtain a fresh lease only after verification. Do not persist leases or automatically re-display old data while waiting. A native backend checks identity both before/after refresh via the coordinator; the app must still handle platform account-change notifications, including identity changes while requests are in flight. If account verification becomes unavailable the coordinator rejects that lease. A failed data fetch preserves prior rows only when re-verification succeeds. Offline cached content is read-only and must not be represented as fresh authoritative data.

## After a server write

When your own cloud mutation succeeds, you can call `applyCommittedChanges(saved:deleted:session:)` with complete confirmed records and exact confirmed deleted IDs; this updates **only SQLite**. Alternatively `invalidate(session:)` removes that local cache namespace and invalidates its lease. Never enqueue or replay cloud mutations from these snapshots. If a zone checkpoint exists, a direct mutation invalidates that checkpoint and starts a new full reconciliation on the next zone refresh, because the direct record may be newer than an earlier token.

[Back to CloudKitStash](../README.md)
