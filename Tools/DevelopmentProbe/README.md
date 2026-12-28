# Opt-in Development-only interoperability probe

This separate macOS Swift package exercises the actual CloudKitCache package with a signed CloudKit Development identity, only after explicit operator approval. It is not part of the library product, application startup, normal test suite or public CI execution. **The executable must not be run against Production or an existing zone.** No CloudKit schema is created, updated, deployed, deleted or discovered by the probe.

## Preparation without CloudKit access

```sh
swift test --package-path Tools/DevelopmentProbe
swift build --package-path Tools/DevelopmentProbe -c release
```

These commands compile the executable and run only pure configuration/entitlement guard tests. They do not run the probe or contact CloudKit. The package has no credentials, entitlements, embedded profiles or app-specific configuration. The sample JSON deliberately has no account digest and its schema-confirmation and cleanup flags are false. It cannot execute.

The actual executable requires a caller-owned properly provisioned macOS Development test app/process with a compatible App ID, approved container association, signed iCloud entitlements and Apple Development provisioning. It can be embedded/invoked as the executable of such a dedicated test bundle, with an appropriate existing profile and signature, under the owner's existing signing workflow. This repository neither creates a signing identity/profile/App ID/container nor performs any signing. For each newly approved trial independently verify the signed executable and current exact account; the grouped path has not been run live. Do not add a production app's private identifiers to this repository. If the developer lacks a suitable already provisioned environment, stop and separately discuss setup; never change signing or schemas automatically.

The actual process entitlement is read using Security's SecTask API. The executable requires `com.apple.developer.icloud-container-environment = Development`, the *exact* configured container in `com.apple.developer.icloud-container-identifiers`, and CloudKit in `com.apple.developer.icloud-services`. A command-line flag, expected environment string or unsigned entitlement file cannot override this guard. The program constructs a CKContainer only after the actual signature check.

## Required approval and isolated fixture

Before approving a live run, independently inspect the authorized **existing Development** CloudKit schema and indexes (for example in CloudKit Console without changing them). The CloudKit SDK does not provide a reliable schema inspection or a switch that prevents implicit additions to Development schema on record save. Therefore the operator must positively confirm the configured existing record type, an existing Int64 field and an existing String field, plus the fields and indexes for the explicitly selected query mode:

| queryMode | Existing index requirements | Sort validation |
| --- | --- | --- |
| `integerRangeSorted` | Configured existing Int64 field both QUERYABLE and SORTABLE; numeric >= 0 | Ascending expected numeric order over the native pages |
| `textNonempty` | Configured existing String field QUERYABLE; predicate text != empty string. The Int64 field need not have an index. | No sort or order assertion unless the optional sortDateField is specified. |
| `textNonempty` with `sortDateField` | Same String QUERYABLE index, plus an independently confirmed **existing Date/Time** field with SORTABLE index. | Stable synthetic dates and ascending expected date order over pages. |

Requisite record-type queryability must already be supported. If any chosen type/field/index is absent or unverified, **do not execute**. There are no schema administration calls; the operator must not supply an unverified field because Development can implicitly add fields. No fallback creates a type/field/index, promotes schema, or silently substitutes a schema. A separate existing disposable Development container/type with these prerequisites is preferable; any new container/schema needs separate explicit approval and is out of scope here.

Create a private 0600 JSON config from the sample, outside version control, with:

- explicitly select `trialMode: "baseline"` (legacy configs without a mode retain the original baseline), `trialMode: "groupedWriteBack"`, or `trialMode: "conflictHandlers"`. Grouped mode is a new sequence and requires separate approval; it never runs after or silently replaces the baseline in the same zone. The grouped and conflict-handler modes do not need query pagination, but use the same independently verified existing fixture fields and optional Date field.

- exact signed Development container and positively verified existing record type, numeric and String field names; explicitly select queryMode and optionally an already existing sortable Date field with sortDateField only for textNonempty;
- a **fresh random UUID** zone name of the form `CloudKitCacheProbe-<uppercase UUID>`. Generate it once and have the operator approve the literal name before running, then repeat it in approvedZoneName. A mismatch or missing approvedZoneName blocks execution. Never use the example UUID. Only the current user's private database, owner `CKCurrentUserDefaultName`;
- expected SHA-256 of the current account's record name, from a separately approved signed Development identity attestation. The optional `--account-digest --config <private JSON>` mode reads ONLY account status/ID in the exact signed Development container, outputs the digest privately and never lists zones or reads/writes records. The raw account ID is not printed. Keep the digest/config private, never in CI/logs or this repository. `--plan --config ...` is offline and merely validates config/prints the planned synthetic zone; it does not attest the account, inspect schema or launch a live run;
- set `existingDevelopmentSchemaConfirmed` true only after independent schema/index verification; set `cleanupOnSuccess` true only after permission to delete **this exact fresh test zone** after success. The fresh UUID zone must be reserved exclusively for this run; no other clients may write in it. The SDK cannot atomically compare-and-delete a zone.

The account/container identity, literal zone, selected trial mode, synthetic effects and cleanup are all part of the approval. Running `--execute --config <private JSON>` actually creates the zone, writes and deletes selected synthetic records. Do not run it without approval. All direct operations are account/entitlement checked; the cache also uses its scoped identity/lease verification. There is no force, unsafe, alternate-zone, arbitrary-record-ID, resume or production mode. A pre-existing zone causes an immediate stop even if it happens to be empty; the program never adopts it. A new zone is created only after exact absence is observed, returned zone identity and atomic capability match, and its initial inventory is checked to be empty. A failed or ambiguous creation is not retried.

The only five record names, in the one approved zone and one approved existing record type, are `synthetic-a` through `synthetic-e`. Initial numeric values 1–5; String field equals each exact synthetic record name. If and only if sortDateField is explicitly configured, the five records also have distinct immutable synthetic Date values beginning 2023-11-14T22:13:20Z, each one minute apart. All later writes preserve those Dates. These values are deliberately synthetic and not intended for an application's domain schema parser. No other fields, zones, users, schemas, containers, subscriptions, production data or application stores are read or modified. Local SQLite files are under a unique generated owner-only temporary directory for this run, never a user's existing application database.

## Ordered baseline live stages (not run in CI)

| Stage | Checks and bounded effects |
| --- | --- |
| Signature / account / fresh zone | Signed Development, exact container, matching private account digest; exact zone absence then creation, atomic capability, empty inventory. |
| Seed | Single same-zone conditional atomic create of the five synthetic rows; verify returned native IDs, exact configured field set, values and genuine change tags. Optional existing Date values verified when configured. |
| Write-back durable reopen | A: queue 1→11, prove server still reads 1, reopen SQLite in a new cache instance/lease, verify pending value persists and synchronize once; server then 11. This exercises persistent reopen in one process, not an OS killed-process test. |
| Write-through | B: read genuine server metadata, save 2→22, validate actual acknowledged server record and advanced tag, empty outbox. |
| SDK native query / projection | Query only this type/zone using the explicitly selected existing-index predicate, optional configured sort only, limit 2, explicit real cursor continuation (max five pages), all five IDs once, exact numeric/String and optional Date values, actual change tags. For integer mode assert C/D/E/A/B after earlier numeric edits; if Date sort is configured assert A/B/C/D/E. Text-only unsorted mode does not assume order. Batch desiredKeys [] and selected numeric field must exclude String and optional Date; no complete cache state or writable witness from query/projection. Exact SDK index propagation may lag; an incomplete result fails the stage without automatic retries. |
| Atomic save/delete | One native request changes B→32 and C→33, deletes D by ID, checks all per-ID successes and readback. Delete is unconditional by ID, not CAS. |
| Actual competing CAS | After library has prepared the group (A/E→99), deliberate second native conditional writer changes A→41. Then send the already prepared stale group exactly once; require native top-level serverRecordChanged, a matching partial failure, or exact per-ID all-failure results (A serverRecordChanged, E batchRequestFailed); mixed/all-success, unexpected IDs and unrelated errors fail closed. A stays 41 and E stays 5, verified by independent authoritative reads. No replay or split. |
| Durable delta | Read full verified replica/token with a read-only backend into fresh scratch SQLite; close lease. Direct exact synthetic group changes E→55 and deletes C; reopen cache, trace whether native traversal receives nonnil durable token (never print token), require updated E and absent C. |
| Final inventory | Verify exact remaining A/B/E IDs and values 41/32/55; no unexpected records or pages. |
| Optional successful cleanup | Only this run's fresh exact zone, only with cleanupOnSuccess, successful stages, current verified identity and immediate exact-ID inventory and value/field recheck. Delete exact zone once, require exact returned ID and absence. Remove this run's generated synthetic local scratch only after successful confirmed cleanup. |

## Ordered grouped write-back stages (new, not run live or in CI)

Select `trialMode: "groupedWriteBack"` only for a separately approved **new literal UUID zone**. The same signature/account/fresh-empty-zone and seed guards apply as in baseline, using only the existing confirmed record type and fields. Unlike baseline, the grouped trial never deletes an individual remote row. The following stages are mutually exclusive with baseline:

| Stage | Exact bounded effects and evidence |
| --- | --- |
| Native full batch / editable copy | Read all five exact IDs with native `records(for:desiredKeys:nil)` through the facade, verify actual complete fields and change tags, and clone using `editableCopy(of:)`. The copies must carry the same real tags. No write in this stage. |
| Overlapping group queue and durable reopen | Queue A unchanged + B 2→12 via SDK `modifyRecords` (local-only unversioned results), then A unchanged + C 3→13 via the receipt API. Verify distinct group IDs and A revisions, queued states and all five server values/tags unchanged. Close the cache/lease, reopen the same synthetic SQLite file with exclusive ownership, reject old-lease receipt, reacquire exact group/revision receipts from current local B and C. |
| Whole-group ACK and successor | Synchronize with `maxMutations:1`; first group must acknowledge both members, A's genuine tag advances despite unchanged fields, B becomes 12; C/D/E values and tags remain unchanged. Second group remains pending. Synchronize once more: A's tag advances again, C becomes 13, B/D/E unchanged. Outbox empty, receipt `.notPending` (no fabricated server ACK history); independently read all five actual native records. |
| Actual competing native CAS | A unchanged + E 5→55 is durably queued in a separate scratch cache. After exact preflight, one deliberate native conditional writer changes A 1→41, then submit the prepared original group exactly once. Observe the genuine SDK stale error shape (top-level stale or exact stale/aborted peer results) before library classification; verify durable group conflict and actual per-ID causes where available, with no invented ID for top-level failure. Independent readback: A41 with advanced tag, E5 and B/C/D unchanged including tags. Discard only the synthetic local group using its exact receipt; verify native values/tags remain unchanged. |
| Actual commit with deliberately dropped ACK | Queue A41 unchanged + D 4→44, and dependent A41 unchanged + E 5→55. The bounded fault adapter permits only the exact first two-member dispatch; actual same-zone atomic native success must contain complete records with genuine advanced metadata. It then deliberately throws before the local ACK. Verify both groups reconciling, no discard of unresolved attempted group; independent native readback A41 with advanced tag, D44, E5 untouched. Close/reopen same scratch SQLite and reacquire receipts. Run one reconciliation: no replay or successor dispatch, zero acknowledged, first ambiguous conflict with server-changed causes, second inherited ambiguous conflict, actual values/tags unchanged. Explicitly reject discarding predecessor with dependent; local leaf discard then predecessor discard, pending empty, native values unchanged. |
| Final inventory and success cleanup | Exact five IDs only, A41/B12/C13/D44/E5, all configured fields and actual tags present. Immediately before authorized cleanup repeat bounded inventory and direct exact value/field readback, delete only the newly created zone once and verify absence. Remove only this run's local synthetic scratch after success. |

The fault adapters validate exact existing bases, IDs, type, field set, numeric values, String identity and optional immutable Date before forwarding a request. They cannot issue arbitrary records or send a second group. A malformed/uncertain result is a failed trial, not permission to retry. The specifically expected loss-of-ACK simulation is accepted only when the adapter proved actual native success before dropping its result and readback/reopen confirms the conservative no-replay outcome. These tests exercise process-local close/reopen of SQLite and lease, not an OS killed-process or cross-device test. No live grouped-mode trial has been executed for this change.

The program stops on the first failed, unexpected or uncertain stage. It reports only stage, generic error category / CloudKit error code, not raw record content, account or token. No blind resend, implicit recovery, broad zone listing, schema operation or automatic failure cleanup. If any stage fails, the newly created synthetic zone and scratch may remain; do not re-run against that name. Verify the specific previously approved zone read-only under separate approval and compare its inventory to the expected five names, then obtain explicit cleanup approval for that exact residual zone; never delete it based merely on the prefix. Any further attempt uses a new fresh literal approved UUID, and never treats the previous zone as test-owned by the new run. If cleanup acknowledgment is unknown, stop and verify existence separately before considering any action.

This test harness is intentionally a macOS signed probe; normal iOS/macOS compile/fixture tests are maintained separately. The conflict-handler mode has passed a separately approved isolated Development trial, including exact cleanup and absence verification. The caller must still independently approve and attest each new trial. Checks for real push delivery, process termination mid-transaction, multi-device APNs and production interoperability require independent test designs/approval.

## Ordered conflict-handler live stages (not run in CI)

This explicitly selected mode uses the same five synthetic row IDs and verified
existing fields in one new, independently approved UUID zone. It exercises the
merged library's generic opaque metadata using a fixture-only integer handler,
never an application's schema or private data. It must not run with a prior
trial's zone.

| Stage | Expected native verification |
| --- | --- |
| Two local clients / durable reopen | Seed 10, independent +2 and +3, reopen one exact outbox/receipt, converge A15 with unchanged fence fields. |
| Explicit unverified new record | Delete synthetic E only; independent explicit unknown creations 2 and 3 (one reopen) converge E5, no inferred absence. |
| Dependent group rebase | Queue +2 then +3 over C10; external native +3 to C13; converge C18, preserving both intents. |
| Definitive native stale CAS | After preflight, force one deliberate A15→18 competitor; native conditional atomic rejection must leave A18 and B value/tag unchanged. Rebase exact group once to A20. |
| Genuine lost acknowledgement | Forward one real atomic A20→22 commit, drop its response, close/reopen; no handler call, no resend, retained ambiguous conflict, remote remains 22. |
| Absolute server preference / missing fence | A external99 retained; remove synthetic D; relative handler refuses missing fence; Theirs accepts exact absent server group, C18 unchanged, D remains absent. |
| Inventory and cleanup | Only A99, B2, C18, E5; exact fields/native tags; delete only newly created UUID zone once after independent exact verification, then require absence. |

For this mode only, `cleanupOnSuccess=true` also authorizes one failure
cleanup attempt **if explicitly included in the operator's prior approval**.
It requires in-memory proof that this run established matching account,
fresh exact zone absence, returned exact zone identity/capability and empty
initial inventory; every currently present row must have a permitted synthetic
ID/type/field set and one of the bounded test-stage values. Inventory is checked
again immediately before dispatch. Ownership is consumed before deletion;
uncertain delete outcomes or failed verification stop without retry. An
ambiguous creation, unknown inventory, unauthorized cleanup or identity change
must never delete anything. Other modes retain the original no-auto-failure-
cleanup behavior. The isolated local synthetic scratch is retained on failure.

## Apple documentation

- [Development/Production environment entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.icloud-container-environment)
- [Designing and creating a CloudKit database](https://developer.apple.com/documentation/cloudkit/designing-and-creating-a-cloudkit-database) and [schema deployment](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)
- [Private record zones](https://developer.apple.com/documentation/cloudkit/ckrecordzone), [atomic capability](https://developer.apple.com/documentation/cloudkit/ckrecordzone/capabilities-swift.struct/atomic), and [zone deletion](https://developer.apple.com/documentation/cloudkit/ckdatabase/deleterecordzone(withid:))
- [Record zone changes and opaque change tokens](https://developer.apple.com/documentation/cloudkit/ckdatabase/recordzonechanges(inzonewith:since:desiredkeys:resultslimit:))
