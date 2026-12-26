# CloudKit-compatible async Swift database facade

CloudKitCacheDatabase is a distinct actor/type, **not** a subclass of CKDatabase. Its methods use the Apple SDK's record and identifier types, argument labels and async result shapes where feasible. CloudKitDatabaseProtocol is an optional injection protocol to which native CKDatabase and the facade both conform. Exact declarations are compiler-checked against the SDK. The protocol uses explicit arguments; the concrete facade provides the SDK's default arguments. Replacing a variable with the facade does not imply full behavioral parity.

## Initialization and call sites

Given an app-owned signed CKContainer, an exact private custom zone, a verified scope and a durable protected storage URL:

```swift
// Original:
// let db = container.privateCloudDatabase
// Compatibility facade:
let db = try await CloudKitCacheDatabase.connect(
    fileURL: storeURL, container: container, zoneID: zoneID,
    expectedScope: scope, readPolicy: .cacheOnly, writePolicy: .writeBack,
    verifiedEnvironment: actualSignedCloudKitEnvironment
)

// Familiar async SDK method names and result shapes:
let record = try await db.record(for: id)
record["count"] = NSNumber(value: Int64(42))
let result = try await db.modifyRecords(
    saving: [record], deleting: [],
    savePolicy: .ifServerRecordUnchanged, atomically: true
)
let saved = try result.saveResults[id]?.get()
let status = try await db.syncStatus(for: id) // writeBack: pending, not server ACK
```

The example assumes a full existing cached record. A cache miss is unknown, not a server unknownItem. Use explicit refreshRecord(for:) or zone synchronization to populate the cache. A new unversioned record requires a full exact-ID fetch that establishes confirmed absence in the current verified lease. Never infer absence from a cache miss. The initializer can also accept an already activated cache/session; users must provide actual signed CloudKit environment, not a hardcoded guess.

## Independent read and write policies

- Read policy `.cacheOnly` (new initializer default) returns complete effective cached values, including stale/pending values; unknown means `cacheMiss`. There is no hidden network fallback. Use `refreshRecord(for:)` or inbound-only `refreshZone()` explicitly (available with either write policy). `.remoteConfirmed` performs an authoritative online read, checks genuine archived server system fields, and does not overlay pending local values. This is independent of the write policy.
- Write policy `.writeBack` means a single full absolute save returns a durably accepted local value, not a server ACK. Returned local copies carry no invented change tag. The caller queries `syncStatus(for:)` and `events()`, then synchronizes explicitly or opts into in-process automatic triggers. For an existing record, the facade tracks a bounded weak witness of the exact issued object's confirmed tag or local revision. Stale/untracked or incomplete objects cannot overwrite newer local state. Re-read after a superseded/acknowledged pending revision. Do not concurrently mutate the same CKRecord across tasks.
- Write policy `.writeThrough` means online conditional save, with no offline acceptance or queue. Native construction opens the protected store exclusively; real SDK save results are returned. An existing cached read is still not a remote version guarantee: verify the exact complete base and its observed tag before conditional submission, or fail explicitly. Legacy injected single-save-only backends retain the existing strict single-save path but cannot implement a group; native online group transport requires exclusive owner.
- Construction with the legacy `mode: .localFirst` remains equivalent to cacheOnly + writeBack; `mode: .remoteConfirmed` maps to remoteConfirmed + writeThrough. The legacy mode property reflects the write shorthand only with mixed independent policies; inspect readPolicy/writePolicy instead.

## Async API compatibility matrix

### Reads (independent)

| Method | cacheOnly | remoteConfirmed |
| --- | --- | --- |
| record(for:), fetch(withRecordID:) | complete effective cache, unversioned copy, cacheMiss on unknown | authoritative online, genuine metadata; verified missing maps to unknownItem |
| records(for:desiredKeys:) | up to 100 unique IDs, per-ID Result, nil desiredKeys | same bound, authoritative sequential reads, nil desiredKeys |
| non-nil desiredKeys (including []) | notImplemented | notImplemented |
| matching query / opaque cursor continuation | notImplemented | notImplemented |
| recordZoneChanges(inZoneWith:since:desiredKeys:resultsLimit:) | notImplemented; single durable checkpoint owner | notImplemented |

### Writes

| Method / options | writeBack | writeThrough |
| --- | --- | --- |
| save(_ record: CKRecord) | complete witnessed, durable single-value local acceptance | strict online conditional save, actual server result |
| modifyRecords: one save / no delete / CAS / atomic true | same single-value local acceptance | one online request |
| modifyRecords: multiple saves and/or IDs to delete / CAS / atomic true | online-confirmed only with explicit onlineAtomicOperations: .allowed; otherwise notImplemented | online-confirmed, single native atomic operation |
| deleteRecord(withID:) | same online-only opt-in | online unconditional ID deletion |
| empty request, other policies, atomically false | notImplemented before effects | notImplemented before effects |
| cross-zone, duplicate/overlapping IDs, unsupported values, limits | validation error before mutation | validation error before mutation |
| zone/subscription administration, raw zone changes, unsupported SDK methods | notImplemented; no implicit native bypass | same |

All modes use the exact private database/zone scope. Read-only injected cache rejects writes. Account/container status and system notifications remain original SDK APIs; no interception. See [Issue #9](https://github.com/cybergarage/cloudkit-cache-swift/issues/9) for planned online query/cursor/projection and zone capability read; these remain unimplemented in this write slice.

## Online atomic operations

```swift
let db = try await CloudKitCacheDatabase.connect(
    fileURL: storeURL, container: container, zoneID: zoneID,
    expectedScope: scope, readPolicy: .remoteConfirmed,
    writePolicy: .writeThrough, verifiedEnvironment: actualSignedCloudKitEnvironment
)
// first and second obtained from full facade reads and edited by caller
let results = try await db.modifyRecords(
    saving: [first, second], deleting: [obsoleteID],
    savePolicy: .ifServerRecordUnchanged, atomically: true
)
let saved = try results.saveResults[first.recordID]!.get()
try results.deleteResults[obsoleteID]!.get()
```

Write-back callers may opt in at construction using `onlineAtomicOperations: .allowed`. This does not turn groups or deletes into offline work. Injected backends must implement CloudAtomicWriteBackend and explicitly create a CloudKitCache with `exclusiveOwner: true`. A protected advisory ownership lock excludes other current library connections to that store, including other processes. Use one coordinator per store; do not concurrently write the SQLite file directly or with older library versions that do not participate in this lock. No new CloudKit schema or record type.

The full request is bounded to at most 100 combined records, with a 1 MiB conservative encoded draft/base/ID budget; unsupported fields and excessive size fail rather than splitting. Exact zone capability .atomic and current account/lease are checked; scope-wide pending work, conflicts or busy synchronization prevent dispatch. Affected disposable replica rows and prior token/stage are invalidated before a single native request. Deletes may cascade, so any request that includes deletion invalidates the whole disposable zone replica, not the durable outbox or other scopes. Readback/reconciliation via refreshRecord(for:) or inbound-only refreshZone() is required after uncertainty or invalidation.

**Deletion is not CAS.** CloudKit receives IDs for deletes; the save policy protects saved records only. Pre-reading a delete does not make it version-conditional. Domain code may have its own conditional guard record if all competing writers participate, but the library never invents one. There is no automatic delete/group replay, even after lost acknowledgement. Native per-ID and top-level errors propagate; malformed/mixed atomic acknowledgement is unconfirmed and must not be replayed. Complete confirmed server results may repopulate the disposable cache in one transaction. If cache publication fails after a genuine acknowledged success, return that success, leave cache invalidated, and emit cachePublicationFailed. Do not mistake an unsuccessful cache publication for a failed server mutation. On account revocation, stale session responses are suppressed.

## Validation and limits

The compiler verifies record IDs, CKRecord, async method signatures, CKDatabase result dictionaries, query cursor and zone-change tuple types against the deployed SDK; the same injected protocol call site compiles for both types. Synthetic tests verify unversioned offline copies, complete zero/missing fields, stale mutable witnesses, explicit creation absence, per-ID batch shape, all unsupported method guards, scope revocation, strict no-queue unknown outcome and no fabricated system metadata. A fake backend's synthetic change tag is intentionally rejected as genuine server metadata. Real signed server metadata round-trip, any actual CloudKit server conditional save or network semantics await separately approved disposable-development-zone verification.
