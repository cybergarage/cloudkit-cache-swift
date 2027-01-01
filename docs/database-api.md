# Database API

## Familiar CloudKit SDK methods

CloudKitStashDatabase exposes a source-compatible async subset of CKDatabase using CKRecord, CKRecord.ID and native argument/result types. Choose independent readPolicy (.cacheOnly or .remoteConfirmed) and writePolicy (.writeBack or .writeThrough) at construction. Write-back returns durable local acceptance with observable pending state; write-through waits for the actual server result. Same-zone atomic multiple saves/deletes are online only, never queued or split, and require an exclusive cache owner. In write-back mode these online-only operations require explicit onlineAtomicOperations: .allowed. Record deletion is unconditional by record ID, not conditional on a change tag. Unsupported options and methods throw CacheError.notImplemented before side effects; no fabricated cursor or implicit native bypass. See the [SDK compatibility matrix and sample](sdk-compatibility.md).

## Native online searches and projections

The same facade also exposes native async `records(matching:inZoneWith:desiredKeys:resultsLimit:)`, `records(continuingMatchFrom:desiredKeys:resultsLimit:)`, explicitly projected `records(for:desiredKeys:)`, and exact `recordZone(for:)`. These methods require an online verified account even with cacheOnly read policy. They return genuine SDK result/error objects and actual opaque query cursors rather than inventing local query results. Use an exact configured zone (the SDK's nil all-zone default is deliberately unsupported). The default `CKQueryOperation.maximumResults` maps to a bounded **100 results per request**; positive explicit limits up to 100 retain their value. Continue explicitly with the exact issued cursor, same facade/session and same desiredKeys. No automatic paging or offline fallback.

```swift
let query = CKQuery(recordType: "Example", predicate: NSPredicate(value: true))
query.sortDescriptors = [NSSortDescriptor(key: "count", ascending: false)]
var page = try await db.records(matching: query, inZoneWith: zoneID,
                                desiredKeys: ["count"], resultsLimit: 100)
// Handle each native per-ID Result and explicitly request another page:
if let cursor = page.queryCursor {
    page = try await db.records(continuingMatchFrom: cursor,
                                 desiredKeys: ["count"], resultsLimit: 100)
}
```

Neither full search pages nor partial projections change the complete confirmed replica, pending/outbox values, confirmed absence proofs or durable zone token. Query results do not overlay pending values or imply a whole-zone inventory. They are **read-only values with no save witness**; obtain a fresh full exact-ID returned record with `refreshRecord(for:)` before editing through the facade. `desiredKeys: nil` means all keys for a query, `[]` means system metadata only, and a nonempty list means selected fields. The exact-ID batch API with nil uses a single native complete-record fetch in `remoteConfirmed` mode (up to 100 IDs); cacheOnly remains an effective local read, and older injected backends without the optional full batch capability retain their per-ID fallback. The batch returns the actual native per-ID record/error results. Complete supported records and authoritative per-ID not-found responses publish in one local transaction; unsupported complete native values remain read-only and invalidate any older disposable replica rather than being partially cached. Other per-ID errors retain the prior row as stale, never imply absence. Up to four disjoint exact-ID read calls can overlap; requests sharing an ID, a fifth call or an exclusive mutation/zone traversal are rejected with `refreshInProgress`. No additional native fetch or retry. Its non-nil projection is native online and read-only. Zone/subscription administration and independent raw zone-change token traversal remain unsupported.

[Back to CloudKitStash](../README.md)
