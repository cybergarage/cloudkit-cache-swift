# Opt-in Development-only interoperability probe

This separate macOS Swift package exercises the actual CloudKitCache package with a signed CloudKit Development identity, only after explicit operator approval. It is not part of the library product, application startup, normal test suite or public CI execution. **The executable must not be run against Production or an existing zone.** No CloudKit schema is created, updated, deployed, deleted or discovered by the probe.

## Preparation without CloudKit access

```sh
swift test --package-path Tools/DevelopmentProbe
swift build --package-path Tools/DevelopmentProbe -c release
```

These commands compile the executable and run only pure configuration/entitlement guard tests. They do not run the probe or contact CloudKit. The package has no credentials, entitlements, embedded profiles or app-specific configuration. The sample JSON deliberately has no account digest and its schema-confirmation and cleanup flags are false. It cannot execute.

The actual executable requires a caller-owned properly provisioned macOS Development test app/process with a compatible App ID, approved container association, signed iCloud entitlements and Apple Development provisioning. It can be embedded/invoked as the executable of such a dedicated test bundle, with an appropriate existing profile and signature, under the owner's existing signing workflow. This repository neither creates a signing identity/profile/App ID/container nor performs any signing. Actual signed launch is an unverified prerequisite. Do not add a production app's private identifiers to this repository. If the developer lacks a suitable already provisioned environment, stop and separately discuss setup; never change signing or schemas automatically.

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

- exact signed Development container and positively verified existing record type, numeric and String field names; explicitly select queryMode and optionally an already existing sortable Date field with sortDateField only for textNonempty;
- a **fresh random UUID** zone name of the form `CloudKitCacheProbe-<uppercase UUID>`. Generate it once and have the operator approve the literal name before running, then repeat it in approvedZoneName. A mismatch or missing approvedZoneName blocks execution. Never use the example UUID. Only the current user's private database, owner `CKCurrentUserDefaultName`;
- expected SHA-256 of the current account's record name, from a separately approved signed Development identity attestation. The optional `--account-digest --config <private JSON>` mode reads ONLY account status/ID in the exact signed Development container, outputs the digest privately and never lists zones or reads/writes records. The raw account ID is not printed. Keep the digest/config private, never in CI/logs or this repository. `--plan --config ...` is offline and merely validates config/prints the planned synthetic zone; it does not attest the account, inspect schema or launch a live run;
- set `existingDevelopmentSchemaConfirmed` true only after independent schema/index verification; set `cleanupOnSuccess` true only after permission to delete **this exact fresh test zone** after success. The fresh UUID zone must be reserved exclusively for this run; no other clients may write in it. The SDK cannot atomically compare-and-delete a zone.

Both the account/container identity and literal zone are part of the approval. Running `--execute --config <private JSON>` actually creates the zone, writes and deletes selected synthetic records. Do not run it without approval. All direct operations are account/entitlement checked; the cache also uses its scoped identity/lease verification. There is no force, unsafe, alternate-zone, arbitrary-record-ID, resume or production mode. A pre-existing zone causes an immediate stop even if it happens to be empty; the program never adopts it. A new zone is created only after exact absence is observed, returned zone identity and atomic capability match, and its initial inventory is checked to be empty. A failed or ambiguous creation is not retried.

The only five record names, in the one approved zone and one approved existing record type, are `synthetic-a` through `synthetic-e`. Initial numeric values 1–5; String field equals each exact synthetic record name. If and only if sortDateField is explicitly configured, the five records also have distinct immutable synthetic Date values beginning 2023-11-14T22:13:20Z, each one minute apart. All later writes preserve those Dates. These values are deliberately synthetic and not intended for an application's domain schema parser. No other fields, zones, users, schemas, containers, subscriptions, production data or application stores are read or modified. Local SQLite files are under a unique generated owner-only temporary directory for this run, never a user's existing application database.

## Ordered live stages (future, not run in CI)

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
| Optional successful cleanup | Only this run's fresh exact zone, only with cleanupOnSuccess, successful stages, current verified identity and immediate exact-ID inventory recheck. Delete exact zone once, require exact returned ID and absence. Remove this run's generated synthetic local scratch only after successful confirmed cleanup. |

The program stops on the first failed, unexpected or uncertain stage. It reports only stage, generic error category / CloudKit error code, not raw record content, account or token. No blind resend, implicit recovery, broad zone listing, schema operation or automatic failure cleanup. If any stage fails, the newly created synthetic zone and scratch may remain; do not re-run against that name. Verify the specific previously approved zone read-only under separate approval and compare its inventory to the expected five names, then obtain explicit cleanup approval for that exact residual zone; never delete it based merely on the prefix. Any further attempt uses a new fresh literal approved UUID, and never treats the previous zone as test-owned by the new run. If cleanup acknowledgment is unknown, stop and verify existence separately before considering any action.

This test harness is intentionally a macOS signed probe; normal iOS/macOS compile/fixture tests are maintained separately. Checks for real push delivery, process termination mid-transaction, multi-device APNs and production interoperability require independent test designs/approval. No live trial has been executed for this change.

## Apple documentation

- [Development/Production environment entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.icloud-container-environment)
- [Designing and creating a CloudKit database](https://developer.apple.com/documentation/cloudkit/designing-and-creating-a-cloudkit-database) and [schema deployment](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)
- [Private record zones](https://developer.apple.com/documentation/cloudkit/ckrecordzone), [atomic capability](https://developer.apple.com/documentation/cloudkit/ckrecordzone/capabilities-swift.struct/atomic), and [zone deletion](https://developer.apple.com/documentation/cloudkit/ckdatabase/deleterecordzone(withid:))
- [Record zone changes and opaque change tokens](https://developer.apple.com/documentation/cloudkit/ckdatabase/recordzonechanges(inzonewith:since:desiredkeys:resultslimit:))
