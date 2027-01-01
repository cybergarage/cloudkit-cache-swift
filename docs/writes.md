# Saving changes

## Opt-in local-first saves

Select a CloudWriteBackend (the separate NativeCloudKitWriteBackend implements Apple conditional save) and explicitly set writeMode: .enabled on CloudKitStash. Use a durable protected app data directory, not a disposable cache directory. The default read-only adapter/API never sends writes. The low-level singleton API accepts **complete absolute single-record values**, not increments, offline hard delete, query mutation, rename or transfer. Use the SDK facade below for explicitly enabled save-only atomic groups.

```swift
// Given a write-enabled cache & a verified session with a confirmed existing
// record (or an explicit successful exact-ID refresh proving absence):
let draft = RecordDraft(id: id, recordType: "Example", fields: ["count": .integer(7)])
let receipt = try await cache.save(draft, completeness: .complete, session: session)
let effective = try await cache.record(id: id, session: session) // pending local value
let status = try await cache.localWriteStatus(session: session)
let result = try await cache.synchronize(session: session) // conditional remote save
```

The receipt means **local durable acceptance**, not a CloudKit acknowledgment. record(id:session:) and records(ofType:...) overlay pending/conflicted edits; existing cachedRecord/cachedRecords expose confirmed replica only. Observe events(session:) and requery effective record/status. The same coordinator owns inbound zone changes and outbound work. Optional setAutomaticSynchronization(true,session:) explicitly enables one in-app verified lease, and local saves plus caller notifySynchronizationOpportunity (after reconnect/foreground/push) trigger bounded work. Activation/sign-in alone never uploads old work; no polling or OS background delivery guarantee.

Unsent absolute revisions may coalesce; an attempted A never gets overwritten by later B, which remains visible and is promoted only after A's exact confirmed/observed acknowledgment. An indeterminate response is reconciled by exact-record read before any retry. If a matching absolute server value is observed, the intent is satisfied, not proven exactly-once. A conflicting change or remote deletion is retained as an explicit conflict. An attempted new creation followed by an absent record is unresolved, never silently recreated. Explicit user-directed discardPending checks the exact latest revision and disallows an indeterminate in-flight submission. It only discards local pending work and never deletes a CloudKit record.

The outbox is user data; replica invalidation, full reconciliation, token expiry and account switch never erase it. Never delete the SQLite file as a disposable cache once write mode is used. No offline queue transfer or auto-reupload when another account signs in. See [write design](local-first-writes.md) for CAS, state-machine and limits. The [local v4 group-storage and atomic synchronization](durable-atomic-group-storage.md) preserves queued singleton behavior and additionally supports explicitly enabled SDK-shaped same-zone save-only grouped write-back.

## Save-only atomic write-back (explicit opt-in)

```swift
let db = try await CloudKitStashDatabase.connect(
    fileURL: storeURL, container: container, zoneID: zoneID,
    expectedScope: scope, readPolicy: .cacheOnly, writePolicy: .writeBack,
    atomicWriteBackGroups: .enabled,
    verifiedEnvironment: actualSignedCloudKitEnvironment
)
// Full cache-issued records or exact confirmed-absence creations.
let editable = try await db.editableCopy(of: first)
editable["count"] = NSNumber(value: 42)
let result = try await db.modifyRecords(saving: [editable, second], deleting: [],
                                        savePolicy: .ifServerRecordUnchanged, atomically: true)
let local = try result.saveResults[editable.recordID]!.get() // local acceptance, not server ACK
let receipt = try await db.pendingAtomicGroup(for: local) // while still pending
if let receipt { let status = try await db.syncStatus(for: receipt) }
let outcome = try await db.synchronize()
```

Every member must be a complete value with an exact confirmed or pending witness (or verified absence for new records). All are accepted in one local SQLite transaction, returned unversioned, and delivered through one native atomic same-zone conditional save. No split or automatic retry from unknown outcome; uncertain value convergence cannot resolve causal dependencies. The optional `saveAtomicGroup(_:)` returns the exact local receipt with the accepted records directly. `syncStatus(for:)` exposes current pending state and known per-ID failure evidence; `.notPending` is not a server ACK or history. Reacquire receipts from effective local records after lease changes. `discardAtomicGroup(_:)` is an explicit caller-confirmed local-only, whole leaf-group discard; unresolved attempts, dependents and foreign leases are rejected. Do not discard automatically. Existing `onlineAtomicOperations: .allowed` behavior is unchanged when grouped write-back is disabled; with both enabled, save-only multi-record groups use local acceptance, while mixed/hard deletes stay online-only and require an empty outbox. Actual signed grouped write-back interoperability still requires separately approved Development verification.

## Atomic group conflict resolution

Optional `ConflictHandler` implementations can resolve definitively rejected save-only atomic groups using complete base/local/server values. Reject is the default; Ours, Theirs and custom handlers are available. Opaque operation metadata and explicit unverified creation are opt-in. See [the conflict-handler contract](conflict-handlers.md).

[Back to CloudKitStash](../README.md)
