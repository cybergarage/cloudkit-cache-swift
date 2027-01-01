# CloudKit API compatibility

`CKDatabase` and `CloudKitStashDatabase` both conform to
[`CloudKitDatabaseProtocol`](../Sources/CloudKitStash/CloudKitDatabaseProtocol.swift).
The compiler checks the method signatures against the Apple SDK. The protocol
requires explicit arguments. The concrete types may provide defaults.

**Compatibility covers call sites, not identical behavior.** The Stash actor is
not a `CKDatabase` subclass. It verifies one private custom zone at a time.
Code that requires a concrete `CKDatabase` must be adapted. Methods outside
this protocol are not automatically available or forwarded.

## Method coverage

All 14 protocol signatures are listed below. **Supported** means implemented
within the verified scope and [record model](cache-model.md). **Conditional**
means a specific policy, argument or online capability is required.
**Unsupported** means the signature exists but the Stash implementation
throws `CacheError.notImplemented`. These limits do not apply to a native
`CKDatabase` passed through the same protocol.

| Async method | Status | Behavior in CloudKitStashDatabase |
| --- | --- | --- |
| `record(for:)` | Supported | Full record by ID. Choose a local read or a server-confirmed read. |
| `records(for:desiredKeys:)` | Conditional | Up to 100 unique IDs. Pass nil for full records. Any non-nil projection, even an empty array, is online and read-only. |
| `save(_: CKRecord)` | Conditional | Requires a write-capable store and a complete record with a verified base or confirmed absence. See [write policies](#independent-read-and-write-policies). |
| `modifyRecords(saving:deleting:savePolicy:atomically:)` | Conditional | Nonempty, same-zone, atomic requests with `.ifServerRecordUnchanged` only. See [group and delete rules](#writes). |
| `deleteRecord(withID:)` | Conditional | Online only, unconditional by ID. In write-back mode explicitly allow online atomic operations. |
| `records(matching:inZoneWith:desiredKeys:resultsLimit:)` | Conditional | Online, read-only, up to 100 per page. Supply the exact zone ID; nil is unsupported. |
| `records(continuingMatchFrom:desiredKeys:resultsLimit:)` | Conditional | Online only. Reuse a cursor issued for the same active session and projection. |
| `recordZone(for:)` | Conditional | Online capability lookup for the configured zone only. |
| `recordZoneChanges(inZoneWith:since:desiredKeys:resultsLimit:)` | Unsupported | Use [refreshZone()](synchronization.md) instead. Stash owns the checkpoint. |
| `save(_: CKRecordZone)` | Unsupported | Manage zones with native CloudKit. |
| `deleteRecordZone(withID:)` | Unsupported | Manage zones with native CloudKit. |
| `subscription(for:)` | Unsupported | Read subscriptions with native CloudKit. |
| `save(_: CKSubscription)` | Unsupported | Manage subscriptions with native CloudKit. |
| `deleteSubscription(withID:)` | Unsupported | Manage subscriptions with native CloudKit. |

A local save is not a server acknowledgement. Check `syncStatus(for:)` for
pending writes. Queries, projections and zone capability checks always use
the network, even with `.cacheOnly` selected for full record reads.

## Initialization and call sites

Given an app-owned signed CKContainer, an exact private custom zone, a verified scope and a durable protected storage URL:

```swift
// Original:
// let db = container.privateCloudDatabase
// Compatibility facade:
let db = try await CloudKitStashDatabase.connect(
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
- Write policy `.writeBack` means a full absolute save (including save-only groups when explicitly enabled) returns a durably accepted local value, not a server ACK. Returned local copies carry no invented change tag. The caller queries `syncStatus(for:)` and `events()`, then synchronizes explicitly or opts into in-process automatic triggers. For an existing record, the facade tracks a bounded weak witness of the exact issued object's confirmed tag or local revision. Stale/untracked or incomplete objects cannot overwrite newer local state. Re-read after a superseded/acknowledged pending revision. Do not concurrently mutate the same CKRecord across tasks.
- Write policy `.writeThrough` means online conditional save, with no offline acceptance or queue. Native construction opens the protected store exclusively; real SDK save results are returned. An existing cached read is still not a remote version guarantee: verify the exact complete base and its observed tag before conditional submission, or fail explicitly. Legacy injected single-save-only backends retain the existing strict single-save path but cannot implement a group; native online group transport requires exclusive owner.
- Construction with the legacy `mode: .localFirst` remains equivalent to cacheOnly + writeBack; `mode: .remoteConfirmed` maps to remoteConfirmed + writeThrough. The legacy mode property reflects the write shorthand only with mixed independent policies; inspect readPolicy/writePolicy instead.

## Async API compatibility matrix

### Reads (independent)

| Method | cacheOnly | remoteConfirmed |
| --- | --- | --- |
| record(for:), fetch(withRecordID:) | complete effective cache, unversioned copy, cacheMiss on unknown | authoritative online, genuine metadata; verified missing maps to unknownItem |
| records(for:desiredKeys:) | up to 100 unique IDs, per-ID Result, nil desiredKeys | same bound, one native full batch when supported, nil desiredKeys |
| records(for:desiredKeys:) non-nil (including []) | explicit native online projection, read-only | same |
| matching query / opaque cursor continuation | explicit native online query, exact zone, up to 100 per page, read-only | same |
| recordZone(for:) | explicit exact-zone online capability read | same |
| recordZoneChanges(inZoneWith:since:desiredKeys:resultsLimit:) | notImplemented; single durable checkpoint owner | notImplemented |

### Writes

| Method / options | writeBack | writeThrough |
| --- | --- | --- |
| save(_ record: CKRecord) | complete witnessed, durable single-value local acceptance | strict online conditional save, actual server result |
| modifyRecords: one save / no delete / .ifServerRecordUnchanged / atomic true | same single-value local acceptance | one online request |
| modifyRecords: multiple saves, no delete / .ifServerRecordUnchanged / atomic true | whole local acceptance with `atomicWriteBackGroups: .enabled`; otherwise online-confirmed only with `onlineAtomicOperations: .allowed` | online-confirmed, single native atomic operation |
| modifyRecords: mixed save/delete or delete-only / .ifServerRecordUnchanged / atomic true | online-confirmed only with explicit `onlineAtomicOperations: .allowed`; no offline deletion | online-confirmed, single native atomic operation |
| deleteRecord(withID:) | same online-only opt-in | online unconditional ID deletion |
| empty request, other policies, atomically false | notImplemented before effects | notImplemented before effects |
| cross-zone, duplicate/overlapping IDs, unsupported values, limits | validation error before mutation | validation error before mutation |
| zone/subscription administration and raw zone changes | notImplemented; no implicit native bypass | same |

All modes use the exact private database/zone scope. Read-only injected cache rejects writes. Account/container status and system notifications remain original SDK APIs; no interception. [Issue #9](https://github.com/cybergarage/cloudkit-stash/issues/9) describes the design. Query/projection/capability read is now a distinct online read-only exception to cacheOnly; zone/subscription administration and independent raw zone token traversal remain unimplemented.

## Scoped online queries and projection

The native query overloads preserve Apple CKQuery predicate/sort parameters, CKRecord.ID and actual ordered per-ID Results, including native per-record errors and opaque cursor. The exact configured private custom-zone ID is mandatory; nil broad query is notImplemented and another zone/owner is invalidScope. Parameter bounds: positive explicit limits 1–100; the SDK maximumResults sentinel maps to 100, an intentional behavioral difference. No implicit paging, offline fallback, predicate interpreter or artificial query cursor.

```swift
let query = CKQuery(recordType: "Example", predicate: NSPredicate(value: true))
query.sortDescriptors = [NSSortDescriptor(key: "count", ascending: false)]
let page = try await db.records(matching: query, inZoneWith: zoneID,
                                desiredKeys: ["count"], resultsLimit: 100)
for (id, result) in page.matchResults {
    // Actual SDK result for this ID, not a synthesized local overlay.
    let item = try result.get()
    print(id.recordName, item["count"] as Any)
}
if let cursor = page.queryCursor {
    let more = try await db.records(continuingMatchFrom: cursor,
                                    desiredKeys: ["count"], resultsLimit: 100)
    // Handle more.matchResults and the next actual cursor.
}
```

The native adapter and facade retain a bounded weak identity witness (up to 64 live cursors each). The exact original object, configured scope, and same ordered desiredKeys are required; the facade additionally requires the active issuing lease. Nil, empty and selected projection are distinct. A copied, persisted/recreated, foreign-facade/account, evicted or deactivated cursor is rejected as invalidQueryCursor rather than silently passed to another account/zone. Server-side cursor expiration and other native errors propagate subject to verified lease. There is no cursor persistence or fabricated cursor.

A query is neither an exact record refresh nor a complete zone inventory, and cursor pages may be older than direct writes/delta. **Do not update the SQLite confirmed replica, outbox, absence proofs, or durable zone change token from queries.** Full or partial query results are returned as SDK records, including native supported values that are not representable in the replica. They have no write witness. To edit, get a fresh full exact-ID record via refreshRecord(for:) and edit that returned object. Queries never overlay pending values, classify a missing search match as confirmed absence, or delete a cached record. Non-nil desiredKeys on records(for:desiredKeys:) uses one native online projected batch, same read-only contract; nil preserves existing complete policy-driven batch behavior. A query/partial batch is online-only even with cacheOnly. Exact recordZone(for:) returns genuine native capability metadata without creating/deleting a zone.

The existing coordinator serializes these read requests with refresh and outbound sync, checks active identity immediately before/after the native result, rejects out-of-scope/malformed responses, and suppresses results for a cancelled or superseded lease. Local-only pending values may still be accepted independently by write-back while a query awaits its server result; no query cache mutation can overwrite them. An already opted-in local save or explicit sync opportunity deferred by a read fence resumes once when that fence releases; a query alone never initiates upload. See Apple's [query](https://developer.apple.com/documentation/cloudkit/ckdatabase/records(matching:inzonewith:desiredkeys:resultslimit:)), [continuation](https://developer.apple.com/documentation/cloudkit/ckdatabase/records(continuingmatchfrom:desiredkeys:resultslimit:)), [batch records](https://developer.apple.com/documentation/cloudkit/ckdatabase/records(for:desiredkeys:)), and [results limit](https://developer.apple.com/documentation/cloudkit/ckqueryoperation/resultsLimit) API descriptions.

## Save-only grouped write-back and explicit receipts

Enable `atomicWriteBackGroups: .enabled` only with `.writeBack` (default disabled). Native construction acquires the exclusive protected SQLite owner; injected caches must provide `exclusiveOwner: true` and the atomic write transport. With both grouped write-back and `onlineAtomicOperations: .allowed`, save-only groups are locally accepted and mixed/hard deletions remain online-only. A write-through caller cannot enable grouped write-back.

```swift
let edit = try await db.editableCopy(of: first) // same issued complete witness, no extra fetch
edit["count"] = NSNumber(value: 42)
let local = try await db.modifyRecords(saving: [edit, second], deleting: [],
                                       savePolicy: .ifServerRecordUnchanged, atomically: true)
let accepted = try local.saveResults[edit.recordID]!.get() // unversioned local result
if let receipt = try await db.pendingAtomicGroup(for: accepted) {
    let status = try await db.syncStatus(for: receipt)
    // If the caller explicitly confirms dropping this whole local leaf group:
    // try await db.discardAtomicGroup(receipt)
}
```

The optional `saveAtomicGroup(_:)` returns `LocalAtomicGroupAcceptance` directly: exact receipt plus all local unversioned SDK records. Both APIs use the same all-or-nothing local transaction and dispatch later via the same coordinator. All members must be full valid values with current verified local expectations; stale/unverified/unsupported members fail the entire admission. Cancellation before admission commits nothing; if the lease changes after commit, old-scope receipt/result delivery is suppressed while durable work remains in its original scope. A record read with `.cacheOnly` exposes the effective pending overlay; `.remoteConfirmed` intentionally exposes the authoritative remote version only, not already pending edits. Re-read a superseded local witness rather than blindly retry.

`editableCopy(of:)` accepts only a complete record object issued by the same active facade and witness. An ordinary archive/reconstruction or projection is not a trusted full read, even with a change tag. No extra native fetch or invented system metadata. Pending local records stay unversioned. Receipts are exact scope/lease-bound and expose current pending/conflicted state with known per-member evidence; `.notPending` is not a server acknowledgment. Obtain an exact current-lease receipt from the effective record after reopen. Explicit caller-confirmed discard is local-only, whole-group and leaf-first, rejects reconciling/dependent/foreign receipts, and never undoes a server write. The [group design](durable-atomic-group-storage.md) describes conservative unknown-outcome reconciliation and bounds.

## Online atomic operations

```swift
let db = try await CloudKitStashDatabase.connect(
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

Write-back callers may opt in at construction using `onlineAtomicOperations: .allowed`. This does not turn groups or deletes into offline work unless the independent `atomicWriteBackGroups: .enabled` opt-in is set for save-only groups; mixed/deletes remain online-only. Injected backends must implement CloudAtomicWriteBackend and explicitly create a CloudKitStash with `exclusiveOwner: true`. A protected advisory ownership lock excludes other current library connections to that store, including other processes. Use one coordinator per store; do not concurrently write the SQLite file directly or with older library versions that do not participate in this lock. No new CloudKit schema or record type.

The full request is bounded to at most 100 combined records, with a 1 MiB conservative encoded draft/base/ID budget; unsupported fields and excessive size fail rather than splitting. Exact zone capability .atomic and current account/lease are checked; scope-wide pending work, conflicts or busy synchronization prevent dispatch. Affected disposable replica rows and prior token/stage are invalidated before a single native request. Deletes may cascade, so any request that includes deletion invalidates the whole disposable zone replica, not the durable outbox or other scopes. Readback/reconciliation via refreshRecord(for:) or inbound-only refreshZone() is required after uncertainty or invalidation.

**Deletion is not CAS.** CloudKit receives IDs for deletes; the save policy protects saved records only. Pre-reading a delete does not make it version-conditional. Domain code may have its own conditional guard record if all competing writers participate, but the library never invents one. There is no automatic delete/group replay, even after lost acknowledgement. Native per-ID and top-level errors propagate; malformed/mixed atomic acknowledgement is unconfirmed and must not be replayed. Complete confirmed server results may repopulate the disposable cache in one transaction. If cache publication fails after a genuine acknowledged success, return that success, leave cache invalidated, and emit cachePublicationFailed. Do not mistake an unsuccessful cache publication for a failed server mutation. On account revocation, stale session responses are suppressed.

## Validation and limits

The compiler verifies record IDs, CKRecord, async method signatures, CKDatabase result dictionaries, query cursor and zone-change tuple types against the deployed SDK; the same injected protocol call site compiles for both types. Synthetic tests verify unversioned offline copies, complete zero/missing fields, stale mutable witnesses, explicit creation absence, per-ID batch shape, all unsupported method guards, scope revocation, strict no-queue unknown outcome and no fabricated system metadata. A fake backend's synthetic change tag is intentionally rejected as genuine server metadata. Synthetic query fixtures verify exact forwarded sort/predicate/projection, order and per-ID failures, cache/outbox/token isolation, parameter/response scope validation, cancellation and offline errors. Only CloudKit can construct a genuine query cursor: identity/lease/projection registry is tested with opaque synthetic objects and native continuation signature is compiler-checked. Prior native query/conditional-write interoperation was verified in an isolated Development probe; the new grouped write-back public path and its receipt/copy behavior are tested synthetically and still await separately approved signed Development verification.

Optional whole-group [conflict handlers](conflict-handlers.md) use explicit opaque metadata and unverified-creation identifiers on the save-only group overload. They never change the default SDK-shaped read/write semantics.
