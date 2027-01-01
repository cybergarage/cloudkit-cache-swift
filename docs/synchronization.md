# Incremental zone synchronization

The optional `ZoneDeltaBackend` supplies complete, bounded pages and an opaque token. The native adapter uses Apple's private custom-zone changes API with no desiredKeys projection. A page with an unsupported/partial record or any per-record error fails as a whole without advancing its token. Use a zone whose record fields are supported by this package.

```swift
// Given a verified CloudKitStash whose backend conforms to ZoneDeltaBackend:
let updates = try await cache.events(session: session)
let outcome = try await cache.refreshZone(session: session, maxPages: 4, pageLimit: 100)
let status = try await cache.zoneSyncStatus(session: session)
// .moreComing: explicitly schedule another bounded call when appropriate.
// .rebuildRequired: a token expired; a later explicit call starts a full traversal.
// .zoneUnavailable: preserve old stale rows; do not create a zone.
```

## Full traversal and previews

A nil token starts a full traversal. Pages are stored in private staging across calls/relaunches. Existing displayed cache records remain stale but intact; absent records are removed only when the complete traversal is confirmed, and the new snapshot and final token publish atomically. Subsequent incremental pages atomically apply confirmed changes/deletions with the next token. The entire zone stays stale until the final page succeeds. No-change completion updates only a checkpoint timestamp, not all rows.

For provisional presentation before an initial full traversal completes, use
`previewRecord(id:session:)` or the bounded, keyset-paged
`previewRecords(ofType:after:limit:session:)`. These local-only calls require a
current verified session and read validated staged rows only while there is no
previous complete traversal; otherwise they preserve the existing published
snapshot. A returned row is a read-only display snapshot, not an edit witness.
Use `zoneSyncStatus(session:)` to label an incomplete initial preview, and do not
infer deletion, emptiness, or absence from missing rows. Normal cached reads,
CAS, outbox, and atomic publication semantics are unchanged.

## Observing changes

The bounded `AsyncStream<CacheEvent>` is a coalescible local hint: requery on **any** event with the same active lease, not just recordsChanged. It finishes when the lease is invalidated. It contains neither user record content nor raw account IDs or tokens. The library does not itself subscribe to Push, poll, or start tasks on a schedule. Consumers may supply silent Push/foreground/manual refresh triggers. See [zone delta design](zone-delta.md).

[Back to CloudKitStash](../README.md)
