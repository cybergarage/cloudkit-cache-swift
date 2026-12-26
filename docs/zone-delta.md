# Read-only zone delta design

Scope: one verified account/container/signed CloudKit environment/private custom zone at a time. The new feature changes only the local disposable SQLite format, not any caller's CloudKit schema, identifiers, ownership or writes. Initial record cache APIs continue to function with non-delta backends.

## Apple API and rationale

- [CKDatabase.recordZoneChanges](https://developer.apple.com/documentation/cloudkit/ckdatabase/recordzonechanges(inzonewith:since:desiredkeys:resultslimit:)) is a bounded read API. Its async result contains per-record modification results, deletions, an opaque server token and moreComing. Each individual record result must succeed. Fetch without a desiredKeys projection. A nil token is used for initial or complete refetch; only the final confirmed page establishes completion.
- [CKServerChangeToken](https://developer.apple.com/documentation/cloudkit/ckserverchangetoken) conforms to secure coding. Archive only this class using secure coding and store the opaque bytes (max 256 KiB) with a distinct token-format identifier and exact cache scope. Never substitute database-level tokens or deserialize arbitrary classes. A malformed token is an explicit error; callers can request a full reconciliation without deleting published rows.
- [CKFetchRecordZoneChangesOperation](https://developer.apple.com/documentation/cloudkit/ckfetchrecordzonechangesoperation) provides callback-based equivalent concepts. We use the async CKDatabase convenience API (available for the package's supported OS versions).
- [CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5) is worth evaluating later for managed scheduling and bidirectional state. Here it introduces unnecessary lifecycle/send/conflict responsibilities. The caller owns refresh scheduling, remote writes and account event handling. No CloudKit mutation API is added.

## Local transactional state

Local SQLite version 2 adds scope-keyed zone_sync (opaque token, format, rebuilding/incremental mode, dirty/unavailable flags, last complete timestamp, random CAS version) and zone_staging (same immutable snapshots as records). v1 is migrated in a transaction; existing records are preserved. Unknown versions, unrelated stores and corrupt files fail closed. No history, no app-owned data copying and no cloud record types are introduced.

| Situation | Local action |
| --- | --- |
| Initial/full traversal starts | Create/reset staging checkpoint with nil token; leave old records visible as stale. |
| Successful incomplete full page | Apply complete changed/deleted IDs only to staging and commit next token in the same transaction. Existing visible rows unchanged. |
| Final full page succeeds | Atomically apply last stage page, replace published scope from staging, clear staging and save final token/completion time. Only then may omitted old IDs be removed. |
| Incremental page succeeds | Atomically apply authoritative modifications and exact deletions plus token. Mark zone incomplete if moreComing. |
| Final incremental page succeeds | Commit token and completeness timestamp; use zone confirmation time for unchanged records without an all-row rewrite. |
| Error, unsupported/partial record, wrong zone/ID, oversized page or cancelled call | Do not apply that page or advance its token. Previously committed pages remain durable; visible zone is stale/incomplete. |
| Token expires | Reset only staging and checkpoint, keep published records stale; return rebuildRequired. Next explicit call starts nil traversal. |
| Zone unavailable | Same conservative reset, with unavailable status. Never create a zone, discard existing published rows, or assert authoritative absence just from a zone-not-found error. |
| Direct confirmed record upsert/delete after zone sync | Local transaction invalidates checkpoint/stage, preserves current confirmed records, future refresh does full reconciliation. Prevent older token events from regressing newer direct values. |
| Explicit local invalidate | Delete scope records, stage and checkpoint together; revoke lease and finish observers. No other scope affected. |

Every page is a bounded request: at most 100 rows, 1 MiB encoded snapshot, 8 MiB encoded batch, up to ten pages per explicit call (default four). A response exceeding limits or having conflicted/duplicate IDs is rejected, not truncated; caller may reduce pageLimit. A repeating token with changes or moreComing is rejected when detectable; the page budget bounds even nondeterministic opaque token serialization. Large complete zones may use substantial temporary staging disk and a final local replacement transaction; overall eviction/disk quotas remain a follow-up. Use one actor per cache file; checkpoint UUID CAS additionally guards stale overlapping page commits from another handle. The zone is not an authoritative remote snapshot while incomplete.

## Account, freshness, observation

Activation requires current identity. The caller hides prior account cloud content and deactivates upon account/zone/environment changes; remote identity is verified before fetching and again before committing. A stale lease, changed checkpoint or cancellation cannot apply a late page. Explicit invalidation is local only. The library does not acquire additional account privileges or access real records during tests.

Zone status persists across reopen; dirty/rebuilding/unavailable forces stale lookups. A complete traversal checks unchanged inventory too, so effective verification time can use the durable zone completion timestamp. Cached age alone is not a claim that no other device has since edited the remote data. AsyncStream is bounded to latest event, carries status and a local revision only. Any event requests a fresh local query; event delivery is not a durable history, and scopes never share a stream. No automatic polling, subscriptions, retries or write queues.

## Validation

Synthetic backend tests exercise 101 records across bounded pages, old data retention until final full completion/reopen, incremental deletes and unchanged row freshness, oversized/partial page rollback after a preceding valid row, same token on restart, expiration and unavailable zone, token-format change, same-file checkpoint competition, delayed account changes, cancellation, direct write-through reset, observation and local v1 migration. They never construct a live CKContainer or perform network operations. The native adapter is compiled against SDK APIs; actual signed CloudKit server semantics and delivery, disk eviction, power-loss process-kill and full end-to-end integration remain separate validation.
