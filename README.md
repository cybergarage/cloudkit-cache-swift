# CloudKitCache

A small Swift package for a verified, persistent CloudKit record cache with **read-only default behavior and opt-in local-first absolute saves** on iOS 17+ and macOS 14+. Native CloudKit, SQLite3 and Swift concurrency; no third-party runtime dependencies.

This is an initial implementation under development, not a released version. CloudKit remains authoritative. No CloudKit schema creation, offline hard delete, cross-zone writes, background task guarantee or app-owned data migration is performed. Explicit online same-zone atomic writes/deletes use the native API. The opt-in durable outbox accepts conditional single-record saves and explicitly enabled same-zone save-only groups through the same in-app coordinator.

## Model

- A cache scope includes the exact container identifier, **signed CloudKit environment**, private database, verified account record name, custom zone name and owner. A fresh, opaque in-memory session must be obtained through the backend before reading persisted records. The cache never lists stored account namespaces. The application must not display cached records before account verification.
- The SQLite file stores immutable record IDs, record type, change tag, creation/modification timestamps, the exact supported field values and verification timestamp. An absent field and an integer zero are different. Every local write batch is atomic.
- A lookup returns `hit` (within an age threshold), `stale` (age exceeded, a failed refresh, or an incomplete/rebuilding/unavailable zone), or `miss` (unknown, **not** confirmed remote absence). Cached type pages are not a complete remote roster or an arbitrary query interpreter. Only a successful exact-ID refresh, an authoritative delta deletion, or the final confirmed full traversal can automatically remove a cached row.
- Completeness is explicit. A full `CKRecord` is accepted only with caller/backend attestation of a non-projected read. Partial/unknown results and records containing unsupported fields are rejected as a whole; the previous snapshot is unchanged. Supported fields: String, Int64, finite Double, Boolean as NSNumber, Date, Data. Assets, references, locations, arrays and other types are deliberately unsupported. No silent coercion or partial record storage.
- `NativeCloudKitReadBackend` uses read-only CloudKit account and exact-ID record APIs. `CloudRecordBackend` permits an injected backend for testing or app-specific authoritative reads. CloudKit does not expose a public environment property on the container/database; the native adapter **requires** a caller-provided verified signed-environment provider. APNs and CloudKit environments are not interchangeable.
- Maximum 100 cache rows per local apply/query page, 512 fields, 1 MiB encoded payload per record and 8 MiB encoded payload per write batch. Up to four disjoint exact-ID reads may be in flight per cache actor; overlapping IDs, zone traversal, online writes and explicit apply are mutually fenced. Use one actor per file. Zone refresh supports durable delta tokens, full-zone reconciliation and coalescible observation (see below). More field types, aggregate disk/eviction budgets and scheduling are future issues.

## Usage

Use the package product `CloudKitCache` in your Swift package or Xcode project. The following is an entirely synthetic example: no Apple Account or CloudKit connection is required. The backend contract requires verifying the actual signed container/account/zone in production, not returning a hardcoded identity.

```swift
import CloudKitCache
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
    .appendingPathComponent("CloudKitCacheExample-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
let cache = try CloudKitCache(fileURL: directory.appendingPathComponent("cache.sqlite"), backend: backend)
let session = try await cache.activate(expected: scope)
_ = try await cache.refresh(id: id, session: session)
let result = try await cache.cachedRecord(id: id, session: session)
```

The native backend accepts a caller-supplied `CKContainer`, `CKRecordZone.ID` and verified CloudKit environment provider. The caller supplies its own signed entitlements and valid CloudKit schema; this library does not infer/create them. Verify the current account at launch before activating a cache namespace. On account-change notifications, sign-out, zone or environment change, immediately hide previous cloud content and call `await cache.deactivate()`; obtain a fresh lease only after verification. Do not persist leases or automatically re-display old data while waiting. A native backend checks identity both before/after refresh via the coordinator; the app must still handle platform account-change notifications, including identity changes while requests are in flight. If account verification becomes unavailable the coordinator rejects that lease. A failed data fetch preserves prior rows only when re-verification succeeds. Offline cached content is read-only and must not be represented as fresh authoritative data.

When your own cloud mutation succeeds, you can call `applyCommittedChanges(saved:deleted:session:)` with complete confirmed records and exact confirmed deleted IDs; this updates **only SQLite**. Alternatively `invalidate(session:)` removes that local cache namespace and invalidates its lease. Never enqueue or replay cloud mutations from these snapshots. If a zone checkpoint exists, a direct mutation invalidates that checkpoint and starts a new full reconciliation on the next zone refresh, because the direct record may be newer than an earlier token.

## Incremental zone synchronization

The optional `ZoneDeltaBackend` supplies complete, bounded pages and an opaque token. The native adapter uses Apple's private custom-zone changes API with no desiredKeys projection. A page with an unsupported/partial record or any per-record error fails as a whole without advancing its token. Use a zone whose record fields are supported by this package.

```swift
// Given a verified CloudKitCache whose backend conforms to ZoneDeltaBackend:
let updates = try await cache.events(session: session)
let outcome = try await cache.refreshZone(session: session, maxPages: 4, pageLimit: 100)
let status = try await cache.zoneSyncStatus(session: session)
// .moreComing: explicitly schedule another bounded call when appropriate.
// .rebuildRequired: a token expired; a later explicit call starts a full traversal.
// .zoneUnavailable: preserve old stale rows; do not create a zone.
```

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


The bounded `AsyncStream<CacheEvent>` is a coalescible local hint: requery on **any** event with the same active lease, not just recordsChanged. It finishes when the lease is invalidated. It contains neither user record content nor raw account IDs or tokens. The library does not itself subscribe to Push, poll, or start tasks on a schedule. Consumers may supply silent Push/foreground/manual refresh triggers. See [zone delta design](docs/zone-delta.md).

## Opt-in local-first saves

Select a CloudWriteBackend (the separate NativeCloudKitWriteBackend implements Apple conditional save) and explicitly set writeMode: .enabled on CloudKitCache. Use a durable protected app data directory, not a disposable cache directory. The default read-only adapter/API never sends writes. The low-level singleton API accepts **complete absolute single-record values**, not increments, offline hard delete, query mutation, rename or transfer. Use the SDK facade below for explicitly enabled save-only atomic groups.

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

The outbox is user data; replica invalidation, full reconciliation, token expiry and account switch never erase it. Never delete the SQLite file as a disposable cache once write mode is used. No offline queue transfer or auto-reupload when another account signs in. See [write design](docs/local-first-writes.md) for CAS, state-machine and limits. The [local v4 group-storage and atomic synchronization](docs/durable-atomic-group-storage.md) preserves queued singleton behavior and additionally supports explicitly enabled SDK-shaped same-zone save-only grouped write-back.

## Familiar CloudKit SDK methods

CloudKitCacheDatabase exposes a source-compatible async subset of CKDatabase using CKRecord, CKRecord.ID and native argument/result types. Choose independent readPolicy (.cacheOnly or .remoteConfirmed) and writePolicy (.writeBack or .writeThrough) at construction. Write-back returns durable local acceptance with observable pending state; write-through waits for the actual server result. Same-zone atomic multiple saves/deletes are online only, never queued or split, and require an exclusive cache owner. In write-back mode these online-only operations require explicit onlineAtomicOperations: .allowed. Record deletion is unconditional by record ID, not conditional on a change tag. Unsupported options and methods throw CacheError.notImplemented before side effects; no fabricated cursor or implicit native bypass. See the [SDK compatibility matrix and sample](docs/sdk-compatibility.md).

## Save-only atomic write-back (explicit opt-in)

```swift
let db = try await CloudKitCacheDatabase.connect(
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

## Storage and security

Use a dedicated sandbox-protected, owner-only directory (0700) with a unique cache filename. The file is created with 0600 permissions, SQLite no-follow open, application ID and format version checks (v1/v2 first migrate to v3, then v3 to local v4; each migration is transactional and requires exclusive ownership; older libraries refuse v4); symlink/nonregular/hardlinked files, insecure permissions and unexpected WAL files are rejected. SQLite transactions use a rollback journal and full synchronization. A protected empty .owner-lock sidecar provides shared/exclusive advisory ownership between current library connections; leave this sidecar in place and do not use older versions or raw SQLite writers concurrently with an exclusive online-write owner. Corruption fails closed; this package never automatically deletes/repairs an unrelated file. In strictly read-only installations with no queued user work, explicitly discard/rebuild a known disposable replica only under the application's own policy after closing all handles. Once write mode has been used, the file may contain durable user edits: do not treat it as a disposable cache, delete it or exclude it as disposable data. The replica itself is not the authoritative server store.

Records may contain sensitive data. SQLite is **not encrypted by this package**. Use platform sandbox and file protection appropriate to the application; protect the directory and SQLite journal, exclude strictly disposable derived caches from backups as appropriate; retain durable user outbox under your app data retention/backup policy, and handle sign-out/data erasure according to the application's privacy policy. The scope namespace is hashed, not a secret or encryption mechanism. This is not protection against an attacker with access as the same user or the app process.

## Verification

```sh
swift test
xcodebuild -scheme cloudkit-cache-swift -configuration Release \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Tests use synthetic records, SQLite in isolated temporary directories and an injected backend. No live CloudKit subscriptions, accounts, zones, writes or schema are needed. Actual signed iOS/macOS network interoperability, native CloudKit delta semantics and push delivery are not verified; the delta state machine is tested with synthetic pages. A separate [opt-in macOS Development probe](Tools/DevelopmentProbe/README.md) is prepared for isolated synthetic real-server validation under explicit approval. Public CI only builds it and runs the offline safety tests; no executable live invocation, credentials, signing or schema changes.

## License

Apache License 2.0. See [LICENSE](LICENSE).

### Atomic group conflict resolution

Optional `ConflictHandler` implementations can resolve definitively rejected save-only atomic groups using complete base/local/server values. Reject is the default; Ours, Theirs and custom handlers are available. Opaque operation metadata and explicit unverified creation are opt-in. See [the conflict-handler contract](docs/conflict-handlers.md).
