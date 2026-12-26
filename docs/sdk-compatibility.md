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
    expectedScope: scope, mode: .localFirst,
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
let status = try await db.syncStatus(for: id) // localFirst: pending, not server ACK
```

The example assumes a full existing cached record. A cache miss is unknown, not a server unknownItem. Use explicit refreshRecord(for:) or zone synchronization to populate the cache. A new unversioned record requires a full exact-ID fetch that establishes confirmed absence in the current verified lease. Never infer absence from a cache miss. The initializer can also accept an already activated cache/session; users must provide actual signed CloudKit environment, not a hardcoded guess.

Local-first explicitly changes save semantics: it returns a *copy of a durably accepted local value* with no server change tag and no claimed authoritative system fields. The caller queries syncStatus(for:) and events(), calls synchronize or opts into in-process automatic triggers. For an existing record, the facade tracks a bounded weak witness of the exact issued object's observed confirmed tag or local revision; a stale copy or unknown externally projected CKRecord cannot overwrite a newer local value. A projected pending record's old witness expires when that revision is superseded/acknowledged; re-read before a new edit. Do not concurrently mutate one CKRecord instance across tasks.

Remote-confirmed mode retrieves full authoritative values from the backend and reconstructs genuine archived system fields (tag checked against the backend snapshot). A single strict online conditional save is fenced by the same coordinator and requires no pending outbox for the scope. It does not queue, retry or send other records. On uncertain network/ack result it throws; the replica row was invalidated before the attempt, and the caller must re-read to reconcile. It never fabricates a new tag or returns a false server success. Use the returned genuine CKRecord for a subsequent strict edit. A missing/invalid system field archive is an explicit error, not invented metadata.

## Async API compatibility matrix

| Method / option | localFirst | remoteConfirmed |
| --- | --- | --- |
| databaseScope | private fixed | private fixed |
| record(for:), fetch(withRecordID:) (async convenience) | effective complete local cache; unversioned copy; cacheMiss on unknown | exact authoritative online fetch with genuine archived server metadata; confirmed missing maps to unknownItem |
| records(for:desiredKeys:) | bounded up to 100 unique exact IDs, per-ID Result, desiredKeys must be nil | bounded sequential authoritative per-ID reads, per-ID Result, desiredKeys nil only |
| save(_ record: CKRecord) | complete witnessed absolute local save; locally accepted unversioned copy and status | strict online conditional one-record save; genuine server record returned; no queue/replay |
| modifyRecords(saving:deleting:savePolicy:atomically:) | one save / no deletes / ifServerRecordUnchanged / atomically true only; local acceptance | same one-save shape, strict remote acknowledgment |
| records(for:desiredKeys:) non-nil desiredKeys (including []) | notImplemented | notImplemented |
| modifyRecords with groups, deletes, other save policy or atomically false | notImplemented before any effects | notImplemented before any effects |
| deleteRecord(withID:) | notImplemented | notImplemented |
| records(matching:inZoneWith:desiredKeys:resultsLimit:) and records(continuingMatchFrom:desiredKeys:resultsLimit:) | notImplemented (no local predicate/cursor fabrication) | notImplemented (no implicit native bypass) |
| recordZoneChanges(inZoneWith:since:desiredKeys:resultsLimit:) | notImplemented; use synchronize(), one checkpoint owner | notImplemented |
| recordZone(for:), save(CKRecordZone), deleteRecordZone(withID:) | notImplemented | notImplemented |
| subscription(for:), save(CKSubscription), deleteSubscription(withID:) | notImplemented | notImplemented |
| CKContainer accountStatus/userRecordID; CKNotification; CKOperation.add/other unlisted SDK APIs | use original SDK as appropriate; not exposed by facade | same |

Unsupported methods throw CacheError.notImplemented **before** touching backend or SQLite. Do not route arbitrary SDK methods through the facade or assume query completeness, full record-type coverage, or native batching/transport error equivalence. Per-ID reads are intentionally bounded/sequential; future SDK native batching/queries/opaque cursors would require a separate verified implementation. CKDatabase completion-handler APIs and system CKOperation interception are not part of this subset. Single-record strict preflight/version errors use explicit cache conflicts; underlying network errors propagate. No server schema or admin behavior is implemented.

## Validation and limits

The compiler verifies record IDs, CKRecord, async method signatures, CKDatabase result dictionaries, query cursor and zone-change tuple types against the deployed SDK; the same injected protocol call site compiles for both types. Synthetic tests verify unversioned offline copies, complete zero/missing fields, stale mutable witnesses, explicit creation absence, per-ID batch shape, all unsupported method guards, scope revocation, strict no-queue unknown outcome and no fabricated system metadata. A fake backend's synthetic change tag is intentionally rejected as genuine server metadata. Real signed server metadata round-trip, any actual CloudKit server conditional save or network semantics await separately approved disposable-development-zone verification.
