# Opt-in atomic group conflict handlers

The default remains `RejectConflictHandler()`: unresolved conflicts retain
all members and dependent revisions. A caller can install `OursConflictHandler`,
`TheirsConflictHandler` or its own pure synchronous
`ConflictHandler: Sendable`. These handlers operate only on the explicitly
enabled **save-only atomic group** write-back path. Single-record and
write-through APIs retain their existing behavior.

```swift
public protocol ConflictHandler: Sendable {
    func merge(_ context: ConflictContext) throws -> ConflictResolution
}
```

The context contains the entire group: record ID, complete local draft,
complete ancestor and server user fields (or explicit absence/unknown), and
optional opaque `ConflictIntent(data: Data)`. The library never interprets
the metadata, applies arithmetic or assumes a domain schema. It stores it
with the exact original ancestor and immutable revision in the existing
protected local v4 group envelope; no CloudKit fields, indices, zones or
record types are added. Existing v4 envelopes decode using optional fields.
Downgrading a writer while pending new-format work exists is unsupported.

Set the handler on `CloudKitStash(..., conflictHandler: handler)`. Supply
metadata on the cache-only write-back facade:

```swift
let receipt = try await database.saveAtomicGroup(
    [first, second],
    intents: [second.recordID: ConflictIntent(data: applicationIntent)],
    unverifiedCreationIDs: [second.recordID]
)
```

`unverifiedCreationIDs` is optional and explicit: only new unversioned
records without cached/pending identity may be admitted without an exact
absence proof, only as part of this atomic group. Local admission is not
remote creation. On sync the server is read exactly; true absence allows
a conditional create, an existing record requires the handler. Default
SDK-shaped save/modify and single saves do not silently weaken absence
verification. An unknown ancestor is not absence.

## Complete group resolution

Before invoking a handler, verify the same private scope and read complete
server state for every member. Only a never-dispatched mismatch, definite
atomic CAS rejection or a dependent group whose ancestor was rebased may
enter conflict resolution. Unknown transport outcomes never invoke an
application handler; custom handlers must not auto-merge or resend after
an ambiguous ACK. The default retains the prior conservative proof-of-
noncommit behavior on a value-changing record verified unchanged, without
introducing automatic merge or new unverified replay.

- `.merged([RecordDraft])`: exactly one complete draft per original ID and
  record type, validated all-or-none. A single local transaction rebases the
  group onto observed server versions/absence; the next actual submission
  remains conditional and atomic. Rebase and send budgets are bounded.
  Ours uses this resolution with every local draft.
- `.useServer`: accept only the whole, fully observed server group and
  remove the exact rejected local intent transactionally. This is not a
  remote write ACK. Theirs uses this resolution.
- `.unresolved`: preserve pending work and conflict details, including
  blocked successors. A throwing handler, missing member, invalid ID/type,
  partial state or budget exhaustion likewise cannot dispatch a split group.

When a prior group is merged or resolved using the server, later dependent
groups retain their original local ancestor and opaque intent. If the new
authoritative base differs, the handler must resolve the dependent group
rather than silently replay its old absolute draft. Unsupported dependency
graphs fail closed. No ambiguous prior submission can be declared merged.

The handler is application code: do not choose Ours for records that must
not be recreated after remote deletion, or for changed lifecycle/permission
fences without an application-specific validation. Handlers should be
deterministic, bounded, side-effect-free and operate on the whole group.
They cannot publish a server ACK, perform network calls, or split group
members. Existing scope/lease, exclusive-owner, size and FIFO constraints
remain. No hard deletes, cross-zone operations, automatic schema provisioning
or exactly-once guarantee are introduced.
