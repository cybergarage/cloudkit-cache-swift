# CloudKitStash

**Use familiar CloudKit calls with a persistent SQLite cache.** CloudKitStash
supports a [subset of the async `CKDatabase` API](docs/sdk-compatibility.md)
for one verified custom zone in a private CloudKit database. Keep using
`CKRecord`, `CKRecord.ID` and the same method labels in your app.

```swift
import CloudKit
import CloudKitStash

// Pass either a CKDatabase or a configured CloudKitStashDatabase.
func loadRecord(_ id: CKRecord.ID, from db: any CloudKitDatabaseProtocol) async throws -> CKRecord {
    try await db.record(for: id)
}
```

| CloudKit API | What CloudKitStash supports |
| --- | --- |
| Record reads | Read by ID from the cache or CloudKit. A cache miss does not prove deletion. |
| Saves | With `.writeBack`, success means saved locally. With `.writeThrough`, it means confirmed by CloudKit. |
| Queries and deletes | Online only. Queries require an explicit zone. Deletes are never queued. |
| Zone changes and administration | Use `refreshZone()` for cached changes. Use native CloudKit to manage zones and subscriptions. |

**[Full compatibility matrix →](docs/sdk-compatibility.md#method-coverage)** · [Configure the database](docs/sdk-compatibility.md#initialization-and-call-sites) · [Run the offline example](docs/getting-started.md)

**Requirements:** Swift 6.0 or later, iOS 17+ or macOS 14+. No third-party runtime dependencies.

## Installation

Before the first release, add the package in Xcode using
`https://github.com/cybergarage/cloudkit-stash.git` and select the
`CloudKitStash` product. For Swift Package Manager, add the dependency
and product to the corresponding arrays in your manifest:

```swift
// Package dependencies
.package(url: "https://github.com/cybergarage/cloudkit-stash.git", branch: "main")

// Target dependencies
.product(name: "CloudKitStash", package: "cloudkit-stash")
```

## Refresh a record with the lower-level cache

Use a dedicated, protected directory for the database. Verify the account
and zone before displaying cached data. Given a configured backend, a verified
scope and a record ID, refresh and read the local snapshot:

```swift
import CloudKitStash
import Foundation

func readRecord(fileURL: URL, backend: any CloudRecordBackend,
                scope: CacheScope, id: RecordID) async throws -> CacheLookup {
    let cache = try CloudKitStash(fileURL: fileURL, backend: backend)
    let session = try await cache.activate(expected: scope)
    _ = try await cache.refresh(id: id, session: session)
    return try await cache.cachedRecord(id: id, session: session)
}
```

For subsequent local reads, reuse the verified session and call
`cachedRecord` without `refresh`. A miss means “unknown”, not “deleted”.
On account changes, hide the previous account’s data and deactivate its session.

[Try a complete offline example](docs/getting-started.md) with synthetic
records, no iCloud account or entitlements required.

## Documentation

| Task | Guide |
| --- | --- |
| Configure a backend and handle account changes | [Getting started](docs/getting-started.md) |
| Interpret freshness, completeness and limits | [Cache model](docs/cache-model.md) |
| Refresh a zone, preview records and observe updates | [Zone synchronization](docs/synchronization.md) |
| Use CKDatabase-style calls and online queries | [Database API](docs/database-api.md) · [Compatibility matrix](docs/sdk-compatibility.md) |
| Queue edits and resolve conflicts | [Write guide](docs/writes.md) · [Conflict handlers](docs/conflict-handlers.md) |
| Protect the database and pending user edits | [Storage and security](docs/storage.md) |
| Run offline tests and build for iOS | [Verification](docs/verification.md) |

## License

[Apache License 2.0](LICENSE).
