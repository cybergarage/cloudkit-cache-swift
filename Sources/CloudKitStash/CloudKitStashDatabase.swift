// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation

/// Explicit semantic choice despite familiar SDK signature shapes.
public enum CloudKitStashDatabaseMode: Sendable {
    /// Reads effective cached values; save returns durable local acceptance,
    /// not a server record. Returned CKRecords carry no server change tag.
    case localFirst
    /// Reads authoritative remote records and only returns server-confirmed
    /// single-record conditional saves. No offline queue or replay.
    case remoteConfirmed
}

/// Read behavior is independent of write acknowledgement policy.
public enum CloudKitReadPolicy: Sendable {
    /// Return an effective local value (including stale/pending); unknown
    /// records throw cacheMiss. Explicit refresh/synchronization is required.
    case cacheOnly
    /// Exact authoritative network fetch with genuine server metadata.
    case remoteConfirmed
}

public enum CloudKitWritePolicy: Sendable {
    /// Durable local acceptance; sync separately. Save-only groups additionally
    /// require explicit atomicWriteBackGroups opt-in.
    case writeBack
    /// Online conditional save and actual server acknowledgement.
    case writeThrough
}

public enum OnlineAtomicOperations: Sendable {
    case disabled
    /// In writeBack mode, online groups/delete require a live native server
    /// ACK. Explicitly enabled save-only grouped writeBack takes precedence;
    /// mixed/hard deletion is never enqueued.
    case allowed
}

/// Explicit opt-in for save-only multi-record local acceptance in writeBack
/// mode. Existing onlineAtomicOperations behavior is unchanged when disabled.
public enum AtomicWriteBackGroups: Sendable {
    case disabled
    case enabled
}

/// Stable identity of a locally admitted group, not a server acknowledgment.
/// Scope binding is opaque; a different verified account cannot inspect it.
public struct LocalAtomicGroupReceipt: Equatable, Sendable {
    public let groupID: UUID
    public let memberRevisions: [RecordID: UUID]
    let scopeKey: String
    let lease: UUID
}

public enum LocalAtomicGroupStatus: Equatable, Sendable {
    case pending(state: PendingState, memberFailures: [RecordID: GroupMemberFailure])
    /// No matching pending group. Not a server ACK or historical result.
    case notPending
}

public struct LocalAtomicGroupAcceptance: Sendable {
    public let receipt: LocalAtomicGroupReceipt
    /// All records are unversioned local values, never a native server ACK.
    public let records: [CKRecord.ID: CKRecord]
}

public enum DatabaseRecordStatus: Equatable, Sendable {
    case fresh(verifiedAt: Date)
    case stale(verifiedAt: Date)
    case pending(revision: UUID, state: PendingState)
    case notCached
}

/// Source-compatible async subset of CKDatabase for caller dependency
/// injection. No subclassing/interception of the system CloudKit SDK.
public actor CloudKitStashDatabase {
    public nonisolated let databaseScope: CKDatabase.Scope = .private
    public nonisolated let mode: CloudKitStashDatabaseMode
    public nonisolated let readPolicy: CloudKitReadPolicy
    public nonisolated let writePolicy: CloudKitWritePolicy
    public nonisolated let atomicWriteBackGroups: AtomicWriteBackGroups
    private nonisolated let onlineAtomicOperations: OnlineAtomicOperations
    private let cache: CloudKitStash
    private let session: CacheSession
    private var closed = false

    /// A weak object witness marks a complete record issued by this facade,
    /// including its optimistic local revision. Mutable copies from elsewhere
    /// are not assumed complete or silently accepted as existing updates.
    private final class Witness {
        weak var object: CKRecord?
        let id: RecordID
        let type: String
        let expectation: LocalSaveExpectation?
        init(_ object: CKRecord, expectation: LocalSaveExpectation?) {
            self.object = object
            self.id = RecordID(object.recordID); self.type = object.recordType
            self.expectation = expectation
        }
    }
    private var witnesses: [ObjectIdentifier: Witness] = [:]
    private let queryCursors = QueryCursorRegistry<CKQueryOperation.Cursor>()

    public init(cache: CloudKitStash, session: CacheSession, mode: CloudKitStashDatabaseMode) {
        self.cache = cache; self.session = session; self.mode = mode
        self.readPolicy = mode == .localFirst ? .cacheOnly : .remoteConfirmed
        self.writePolicy = mode == .localFirst ? .writeBack : .writeThrough
        self.onlineAtomicOperations = .disabled
        self.atomicWriteBackGroups = .disabled
    }

    public init(cache: CloudKitStash, session: CacheSession, readPolicy: CloudKitReadPolicy = .cacheOnly,
                writePolicy: CloudKitWritePolicy, onlineAtomicOperations: OnlineAtomicOperations = .disabled,
                atomicWriteBackGroups: AtomicWriteBackGroups = .disabled) {
        self.cache = cache; self.session = session; self.readPolicy = readPolicy
        self.writePolicy = writePolicy; self.onlineAtomicOperations = onlineAtomicOperations
        self.atomicWriteBackGroups = atomicWriteBackGroups
        // Legacy mode is retained as a compatibility shorthand; use the
        // individual policies for new integrations.
        self.mode = writePolicy == .writeBack ? .localFirst : .remoteConfirmed
    }

    public static func connect(cache: CloudKitStash, expectedScope: CacheScope,
                               readPolicy: CloudKitReadPolicy = .cacheOnly,
                               writePolicy: CloudKitWritePolicy,
                               onlineAtomicOperations: OnlineAtomicOperations = .disabled,
                               atomicWriteBackGroups: AtomicWriteBackGroups = .disabled) async throws -> CloudKitStashDatabase {
        guard atomicWriteBackGroups == .disabled || writePolicy == .writeBack else { throw CacheError.notImplemented }
        if atomicWriteBackGroups == .enabled { try cache.requireAtomicWriteBackGroups() }
        let session = try await cache.activate(expected: expectedScope)
        return .init(cache: cache, session: session, readPolicy: readPolicy,
                     writePolicy: writePolicy, onlineAtomicOperations: onlineAtomicOperations,
                     atomicWriteBackGroups: atomicWriteBackGroups)
    }

    public static func connect(cache: CloudKitStash, expectedScope: CacheScope,
                               mode: CloudKitStashDatabaseMode) async throws -> CloudKitStashDatabase {
        let session = try await cache.activate(expected: expectedScope)
        return .init(cache: cache, session: session, mode: mode)
    }

    /// Explicit signed-environment and scope configuration remains mandatory.
    /// Choose a durable, sandbox-protected owner-only file for either mode.
    public static func connect(fileURL: URL, container: CKContainer, zoneID: CKRecordZone.ID,
                               expectedScope: CacheScope, mode: CloudKitStashDatabaseMode,
                               verifiedEnvironment: @escaping @Sendable () throws -> CloudEnvironment) async throws -> CloudKitStashDatabase {
        let backend = NativeCloudKitWriteBackend(container: container, zoneID: zoneID, verifiedEnvironment: verifiedEnvironment)
        let cache = try CloudKitStash(fileURL: fileURL, backend: backend, writeMode: .enabled,
                                      exclusiveOwner: mode == .remoteConfirmed)
        return try await connect(cache: cache, expectedScope: expectedScope, mode: mode)
    }

    public static func connect(fileURL: URL, container: CKContainer, zoneID: CKRecordZone.ID,
                               expectedScope: CacheScope, readPolicy: CloudKitReadPolicy = .cacheOnly,
                               writePolicy: CloudKitWritePolicy, onlineAtomicOperations: OnlineAtomicOperations = .disabled,
                               atomicWriteBackGroups: AtomicWriteBackGroups = .disabled,
                               verifiedEnvironment: @escaping @Sendable () throws -> CloudEnvironment) async throws -> CloudKitStashDatabase {
        guard atomicWriteBackGroups == .disabled || writePolicy == .writeBack else { throw CacheError.notImplemented }
        let backend = NativeCloudKitWriteBackend(container: container, zoneID: zoneID, verifiedEnvironment: verifiedEnvironment)
        let cache = try CloudKitStash(fileURL: fileURL, backend: backend, writeMode: .enabled,
                            exclusiveOwner: writePolicy == .writeThrough || onlineAtomicOperations == .allowed || atomicWriteBackGroups == .enabled)
        return try await connect(cache: cache, expectedScope: expectedScope, readPolicy: readPolicy,
                                 writePolicy: writePolicy, onlineAtomicOperations: onlineAtomicOperations,
                                 atomicWriteBackGroups: atomicWriteBackGroups)
    }

    public func deactivate() async {
        closed = true
        witnesses.removeAll()
        queryCursors.removeAll()
        await cache.deactivate()
    }

    private func checkOpen() throws { guard !closed else { throw CacheError.unverifiedScope } }

    private func checkLease() async throws {
        try checkOpen()
        _ = try await cache.localWriteStatus(session: session)
        try checkOpen()
    }

    private func remember(_ record: CKRecord, expectation: LocalSaveExpectation?) {
        rememberBatch([(record,expectation)])
    }

    /// Install every just-issued object as a unit. A bounded group result
    /// cannot evict one of its own witnesses while registering later members.
    /// Previously issued, still-live witnesses are evictable as before.
    private func rememberBatch(_ values: [(CKRecord,LocalSaveExpectation?)]) {
        var additions:[ObjectIdentifier:Witness]=[:]
        for (record,expectation) in values {additions[ObjectIdentifier(record)]=Witness(record,expectation:expectation)}
        witnesses=witnesses.filter{$0.value.object != nil && additions[$0.key]==nil}
        // Each bounded batch contains <=100 records, or <=200 original+local
        // group values; keep the hard cap even for unexpected internal input.
        guard additions.count<=256 else {return}
        while witnesses.count>256-additions.count,let old=witnesses.keys.first {witnesses.removeValue(forKey:old)}
        witnesses.merge(additions){_,new in new}
    }

    private func expectation(for record: CKRecord) throws -> LocalSaveExpectation {
        let key = ObjectIdentifier(record)
        if let witness = witnesses[key], witness.object === record {
            guard witness.id == RecordID(record.recordID), sameBytes(witness.type, record.recordType),
                  let expectation = witness.expectation else { throw CacheError.unverifiedWriteBase }
            return expectation
        }
        // An unrelated SDK record may be a desiredKeys projection. We cannot
        // attest its completeness. Only a brand-new unversioned value may
        // enter the exact-absence creation path; existing values must be
        // issued by a full facade read.
        guard record.recordChangeTag == nil else { throw CacheError.unverifiedWriteBase }
        return .absent
    }

    private func unversioned(_ draft: RecordDraft, expectation: LocalSaveExpectation?) throws -> CKRecord {
        let result = try NativeCloudKitWriteBackend.materialize(
            .init(revision: UUID(), draft: draft, base: .confirmedAbsent), scope: session.scope)
        // This object carries user fields, not a fabricated server version.
        remember(result, expectation: expectation)
        return result
    }

    private func authoritative(_ snapshot: RecordSnapshot) throws -> CKRecord {
        guard let tag = snapshot.changeTag, snapshot.systemFields != nil else { throw CacheError.unverifiableSystemFields }
        do {
            let result = try NativeCloudKitWriteBackend.materialize(.init(revision: UUID(),
                draft: .init(snapshot: snapshot), base: .existing(snapshot)), scope: session.scope)
            guard let actual = result.recordChangeTag, sameBytes(actual, tag) else { throw CacheError.unverifiableSystemFields }
            remember(result, expectation: .confirmed(changeTag: tag))
            return result
        } catch { throw CacheError.unverifiableSystemFields }
    }

    private func localValue(_ value: LocalRecord) throws -> CKRecord {
        switch value {
        case .pending(let pending):
            return try unversioned(pending.draft, expectation: .pending(revision: pending.revision))
        case .confirmed(.hit(let record)), .confirmed(.stale(let record)):
            return try unversioned(.init(snapshot: record.snapshot),
                expectation: record.snapshot.changeTag.map { .confirmed(changeTag: $0) })
        case .confirmed(.miss): throw CacheError.cacheMiss
        }
    }

    private func actualUnknownItem() -> NSError {
        // Only used after this exact ID received an authoritative not-found
        // response. A local cache miss is a distinct CacheError.cacheMiss.
        NSError(domain: CKErrorDomain, code: CKError.Code.unknownItem.rawValue)
    }

    public func record(for recordID: CKRecord.ID) async throws -> CKRecord {
        try checkOpen()
        let id = RecordID(recordID)
        try id.validate(in: session.scope)
        switch readPolicy {
        case .cacheOnly:
            let value = try await cache.record(id: id, session: session)
            try await checkLease()
            return try localValue(value)
        case .remoteConfirmed:
            let value = try await cache.refresh(id: id, session: session)
            try await checkLease()
            switch value {
            case .record(let record): return try authoritative(record.snapshot)
            case .confirmedMissing: throw actualUnknownItem()
            }
        }
    }

    /// Familiar async spelling; modern CKDatabase's actual method is record(for:).
    public func fetch(withRecordID recordID: CKRecord.ID) async throws -> CKRecord {
        try await record(for: recordID)
    }

    /// Explicit exact-ID round-trip; in local-first mode it refreshes the
    /// confirmed replica then returns the effective projection. An observed
    /// absence authorizes one future new-record save in this same lease.
    public func refreshRecord(for recordID: CKRecord.ID) async throws -> CKRecord {
        try checkOpen()
        if readPolicy == .remoteConfirmed { return try await record(for: recordID) }
        let result = try await cache.refresh(id: RecordID(recordID), session: session)
        let local = try await cache.record(id: RecordID(recordID), session: session)
        try await checkLease()
        if result == .confirmedMissing, local == .confirmed(.miss) { throw actualUnknownItem() }
        return try localValue(local)
    }

    public func records(for ids: [CKRecord.ID], desiredKeys: [CKRecord.FieldKey]? = nil) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try checkOpen()
        // Projection, including [] metadata-only, is an explicitly native
        // online read in either policy. It never creates a complete snapshot.
        if let desiredKeys {
            let response = try await cache.projectedRecords(for: ids.map(RecordID.init),
                               desiredKeys: desiredKeys, session: session)
            try await checkLease()
            rememberReadOnly(response.values)
            return response
        }
        guard ids.count <= CloudKitStash.maximumBatch else { throw CacheError.limitExceeded }
        var distinct = Set<RecordID>()
        for id in ids {
            let record = RecordID(id)
            try record.validate(in: session.scope)
            guard distinct.insert(record).inserted else { throw CacheError.duplicateIdentifier }
        }
        if readPolicy == .remoteConfirmed, cache.hasFullBatchTransport() {
            let batch = try await cache.fullRecords(for: ids.map(RecordID.init), session: session)
            try await checkLease()
            let issued:[(CKRecord,LocalSaveExpectation?)]=batch.results.compactMap { (id,value) in
                guard case .success(let record)=value else {return nil}
                let expectation:LocalSaveExpectation?=batch.writable.contains(RecordID(id)) ? record.recordChangeTag.map{.confirmed(changeTag:$0)} : nil
                return (record,expectation)
            }
            rememberBatch(issued)
            return batch.results
        }
        var results: [CKRecord.ID: Result<CKRecord, Error>] = [:]
        var issued:[(CKRecord,LocalSaveExpectation?)]=[]
        for id in ids {
            try Task.checkCancellation()
            do {
                let value=try await record(for:id);results[id] = .success(value)
                let witness=witnesses[ObjectIdentifier(value)]
                // Newly produced values have not yet escaped to the caller.
                // Preserve the exact witness before a later read can evict it.
                issued.append((value,witness?.object === value ? witness?.expectation : nil))
            } catch { results[id] = .failure(error) }
        }
        // Never return an earlier old-account result after a lease switch.
        try await checkLease()
        rememberBatch(issued)
        return results
    }

    /// Clone a complete value issued by THIS facade/lease without another
    /// record fetch. A native genuine version is preserved when available;
    /// pending or cached unversioned values remain unversioned. Arbitrary
    /// archived, projected or foreign-facade records cannot import a witness.
    public func editableCopy(of record: CKRecord) async throws -> CKRecord {
        try checkOpen();try Task.checkCancellation()
        let key=ObjectIdentifier(record)
        guard let witness=witnesses[key], witness.object === record,
              witness.id == RecordID(record.recordID), sameBytes(witness.type,record.recordType),
              let expectation=witness.expectation else {throw CacheError.unverifiedWriteBase}
        let snapshot=try RecordSnapshot(cloudKitRecord:record,completeness:.complete)
        try snapshot.validate(in:session.scope)
        try await checkLease();try Task.checkCancellation()
        guard witnesses[key] === witness else {throw CacheError.staleLocalRevision}
        if case .confirmed(let tag)=expectation, let actual=snapshot.changeTag {
            guard sameBytes(actual,tag) else {throw CacheError.unverifiedWriteBase}
            return try authoritative(snapshot)
        }
        return try unversioned(.init(snapshot:snapshot),expectation:expectation)
    }

    /// Optional application convenience for callers that want an exact local
    /// group receipt. The SDK-shaped modifyRecords method uses this same path.
    /// This method does not wait for or imply a remote atomic acknowledgment.
    public func saveAtomicGroup(_ records: [CKRecord], intents conflictIntents:[CKRecord.ID:ConflictIntent] = [:],
                                unverifiedCreationIDs:Set<CKRecord.ID> = []) async throws -> LocalAtomicGroupAcceptance {
        try checkOpen();try Task.checkCancellation()
        guard writePolicy == .writeBack,atomicWriteBackGroups == .enabled else {throw CacheError.notImplemented}
        try cache.requireAtomicWriteBackGroups()
        guard (2...CloudKitStash.maximumBatch).contains(records.count) else {throw CacheError.limitExceeded}
        let nativeIDs=Set(records.map(\.recordID))
        guard Set(conflictIntents.keys).isSubset(of:nativeIDs),unverifiedCreationIDs.isSubset(of:nativeIDs) else {throw CacheError.invalidRecord}
        var distinct=Set<RecordID>(),intents:[OnlineSaveIntent]=[],local:[CKRecord.ID:CKRecord]=[:]
        // Prebuild all returned SDK-shaped local values before the durable
        // transaction. No post-commit materialization failure can report a
        // locally committed subset as failed; validation affects ALL members.
        for record in records {
            let id=RecordID(record.recordID);try id.validate(in:session.scope)
            guard distinct.insert(id).inserted else {throw CacheError.duplicateIdentifier}
            let expectation=try expectation(for:record)
            if unverifiedCreationIDs.contains(record.recordID) {
                guard record.recordChangeTag == nil,case .absent = expectation else {throw CacheError.unverifiedWriteBase}
            }
            let draft=RecordDraft(snapshot:try RecordSnapshot(cloudKitRecord:record,completeness:.complete));try draft.validate(in:session.scope)
            intents.append(.init(draft:draft,expectation:expectation))
            local[record.recordID]=try NativeCloudKitWriteBackend.materialize(.init(revision:UUID(),draft:draft,base:.confirmedAbsent),scope:session.scope)
        }
        try Task.checkCancellation()
        let receipt=try await cache.stageAtomicGroup(saving:intents,session:session,
            conflictIntents:Dictionary(uniqueKeysWithValues:conflictIntents.map{(RecordID($0.key),$0.value)}),
            unverifiedCreationIDs:Set(unverifiedCreationIDs.map(RecordID.init)))
        // Admission may have committed before a later account switch. Reject
        // the stale response rather than expose old-account data; durable work
        // remains scoped to that account. No blind retry is implied.
        try await checkLease()
        guard Set(receipt.revisions.keys)==distinct else {throw CacheError.corruptedStore}
        var issued:[(CKRecord,LocalSaveExpectation?)]=[]
        for record in records {
            let id=RecordID(record.recordID)
            guard let revision=receipt.revisions[id],let copy=local[record.recordID] else {throw CacheError.corruptedStore}
            let expected=LocalSaveExpectation.pending(revision:revision)
            issued.append((record,expected));issued.append((copy,expected))
        }
        rememberBatch(issued)
        return .init(receipt:.init(groupID:receipt.groupID,memberRevisions:receipt.revisions,scopeKey:session.scope.storageKey,lease:session.generation),records:local)
    }

    /// Obtain an exact scoped receipt for an issued local pending SDK record
    /// (including a result from modifyRecords). Nil is not a server ACK. A
    /// new lease must obtain a new receipt from its own effective record.
    public func pendingAtomicGroup(for record:CKRecord) async throws -> LocalAtomicGroupReceipt? {
        try checkOpen();let key=ObjectIdentifier(record)
        guard let witness=witnesses[key],witness.object === record,
              witness.id==RecordID(record.recordID),sameBytes(witness.type,record.recordType),
              case .pending(let revision)?=witness.expectation else {throw CacheError.unverifiedWriteBase}
        let receipt=try await cache.atomicGroupReceipt(id:witness.id,revision:revision,session:session)
        try await checkLease();guard witnesses[key] === witness else {throw CacheError.staleLocalRevision}
        return receipt
    }

    /// Caller must obtain explicit user consent to discard the whole local
    /// group's durable edits. This does NOT delete/undo anything on CloudKit.
    /// Attempted/reconciling and non-leaf groups are never discarded. Resolve
    /// dependent work from the tail first, using exact current-lease receipts.
    public func discardAtomicGroup(_ receipt:LocalAtomicGroupReceipt) async throws {
        try checkOpen();try Task.checkCancellation()
        try await cache.discardAtomicGroup(receipt,session:session)
        try await checkLease()
    }

    /// Inspect the exact durable pending group. A removed group carries no
    /// durable history; notPending must not be interpreted as remote success.
    public func syncStatus(for receipt: LocalAtomicGroupReceipt) async throws -> LocalAtomicGroupStatus {
        try checkOpen()
        let result=try await cache.atomicGroupStatus(receipt,session:session)
        try await checkLease();return result
    }

    public func save(_ record: CKRecord) async throws -> CKRecord {
        try checkOpen()
        let expectation = try expectation(for: record)
        let draft = RecordDraft(snapshot: try RecordSnapshot(cloudKitRecord: record, completeness: .complete))
        try draft.validate(in: session.scope)
        switch writePolicy {
        case .writeBack:
            let receipt = try await cache.save(draft, completeness: .complete, expectation: expectation, session: session)
            try await checkLease()
            // Update the original object's witness too, if the app ignores
            // the return value and edits the same mutable instance again.
            let witness = LocalSaveExpectation.pending(revision: receipt.revision)
            remember(record, expectation: witness)
            return try unversioned(draft, expectation: witness)
        case .writeThrough:
            if cache.hasOnlineAtomicTransport() {
                let response = try await cache.modifyRecordsRemoteConfirmed(
                    saving: [.init(draft: draft, expectation: expectation)], deleting: [], session: session)
                try await checkLease()
                guard let result = response.saveResults[record.recordID] else { throw CacheError.unconfirmedRemoteWrite }
                let saved = try result.get()
                remember(saved, expectation: saved.recordChangeTag.map { .confirmed(changeTag: $0) })
                return saved
            }
            // Compatibility for pre-existing injected single-write backends.
            let snapshot = try await cache.saveRemoteConfirmed(draft, completeness: .complete,
                                                                expectation: expectation, session: session)
            try await checkLease()
            // Server response must have genuine reconstructible metadata. If
            // materialization fails the network outcome isn't safely usable;
            // don't fabricate a returned CKRecord or automatically retry.
            let saved: CKRecord
            do { saved = try authoritative(snapshot) }
            catch { throw CacheError.unconfirmedRemoteWrite }
            // Strict callers must use the returned genuine server record;
            // the original mutable SDK object still has its old change tag.
            return saved
        }
    }

    public func modifyRecords(saving recordsToSave: [CKRecord], deleting recordIDsToDelete: [CKRecord.ID],
                              savePolicy: CKModifyRecordsOperation.RecordSavePolicy = .ifServerRecordUnchanged,
                              atomically: Bool = true) async throws -> (saveResults: [CKRecord.ID: Result<CKRecord, Error>], deleteResults: [CKRecord.ID: Result<Void, Error>]) {
        // Guard the ENTIRE operation before any side effect.
        guard savePolicy == .ifServerRecordUnchanged, atomically,
              !recordsToSave.isEmpty || !recordIDsToDelete.isEmpty else { throw CacheError.notImplemented }
        let atomicAvailable = cache.hasOnlineAtomicTransport()
        if recordsToSave.count == 1, recordIDsToDelete.isEmpty,
           writePolicy == .writeBack || !atomicAvailable {
            let record = recordsToSave[0]
            return ([record.recordID: .success(try await save(record))], [:])
        }
        if writePolicy == .writeBack, atomicWriteBackGroups == .enabled, recordIDsToDelete.isEmpty {
            let accepted = try await saveAtomicGroup(recordsToSave)
            return (accepted.records.mapValues { .success($0) }, [:])
        }
        guard writePolicy == .writeThrough || onlineAtomicOperations == .allowed else { throw CacheError.notImplemented }
        try checkOpen()
        guard recordsToSave.count <= CloudKitStash.maximumBatch,
              recordIDsToDelete.count <= CloudKitStash.maximumBatch - recordsToSave.count else { throw CacheError.limitExceeded }
        let intents = try recordsToSave.map { record in
            OnlineSaveIntent(draft: .init(snapshot: try RecordSnapshot(cloudKitRecord: record, completeness: .complete)),
                             expectation: try expectation(for: record))
        }
        let response = try await cache.modifyRecordsRemoteConfirmed(
            saving: intents, deleting: recordIDsToDelete.map(RecordID.init), session: session)
        try await checkLease()
        for result in response.saveResults.values {
            if case .success(let record) = result {
                remember(record, expectation: record.recordChangeTag.map { .confirmed(changeTag: $0) })
            }
        }
        return response
    }

    public func syncStatus(for recordID: CKRecord.ID) async throws -> DatabaseRecordStatus {
        try checkOpen()
        let local = try await cache.record(id: RecordID(recordID), session: session)
        try await checkLease()
        switch local {
        case .pending(let value): return .pending(revision: value.revision, state: value.state)
        case .confirmed(.hit(let value)): return .fresh(verifiedAt: value.verifiedAt)
        case .confirmed(.stale(let value)): return .stale(verifiedAt: value.verifiedAt)
        case .confirmed(.miss): return .notCached
        }
    }

    public func syncStatus() async throws -> LocalWriteStatus {
        try checkOpen()
        return try await cache.localWriteStatus(session: session)
    }

    public func events() async throws -> AsyncStream<CacheEvent> {
        try checkOpen()
        return try await cache.events(session: session)
    }

    /// Explicit inbound-only reconciliation for either write policy. In
    /// particular writeThrough never schedules or drains an outbox.
    public func refreshZone(maxPages: Int = 4, pageLimit: Int = CloudKitStash.maximumBatch) async throws -> ZoneRefreshResult {
        try checkOpen()
        let result = try await cache.refreshZone(session: session, maxPages: maxPages, pageLimit: pageLimit)
        try await checkLease()
        return result
    }

    public func synchronize(maxMutations: Int = 10, maxPages: Int = 4, pageLimit: Int = CloudKitStash.maximumBatch) async throws -> LocalSyncResult {
        guard writePolicy == .writeBack else { throw CacheError.notImplemented }
        try checkOpen()
        return try await cache.synchronize(session: session, maxMutations: maxMutations, maxPages: maxPages, pageLimit: pageLimit)
    }

    public func setAutomaticSynchronization(_ enabled: Bool) async throws {
        guard writePolicy == .writeBack else { throw CacheError.notImplemented }
        try checkOpen()
        try await cache.setAutomaticSynchronization(enabled, session: session)
    }

    public func notifySynchronizationOpportunity() async throws {
        guard writePolicy == .writeBack else { throw CacheError.notImplemented }
        try checkOpen(); try await cache.notifySynchronizationOpportunity(session: session)
    }

    // MARK: SDK-shaped native online reads and explicit unsupported subset.
    // Queries never change the confirmed replica, absence proofs, outbox or
    // persisted zone token. A cursor is the genuine native returned object.
    private func rememberReadOnly<S: Sequence>(_ results: S) where S.Element == Result<CKRecord, Error> {
        rememberBatch(results.compactMap{result in
            if case .success(let record)=result{return (record,nil)}
            return nil
        })
    }

    public func deleteRecord(withID recordID: CKRecord.ID) async throws -> CKRecord.ID {
        let result = try await modifyRecords(saving: [], deleting: [recordID],
                                             savePolicy: .ifServerRecordUnchanged, atomically: true)
        guard let deleted = result.deleteResults[recordID] else { throw CacheError.unconfirmedRemoteWrite }
        try deleted.get()
        return recordID
    }

    public func records(matching query: CKQuery, inZoneWith zoneID: CKRecordZone.ID? = nil,
                        desiredKeys: [CKRecord.FieldKey]? = nil,
                        resultsLimit: Int = CKQueryOperation.maximumResults) async throws ->
        (matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], queryCursor: CKQueryOperation.Cursor?) {
        try checkOpen()
        // The nil SDK default searches all zones; a scoped cache may never
        // broaden the user's explicit zone. Preserve caller query semantics.
        guard let zoneID else { throw CacheError.notImplemented }
        guard sameBytes(zoneID.zoneName, session.scope.zoneName),
              sameBytes(zoneID.ownerName, session.scope.zoneOwnerName) else { throw CacheError.invalidScope }
        try validateProjection(desiredKeys)
        let limit = try boundedQueryLimit(resultsLimit)
        // CKQuery's type/predicate are immutable; sortDescriptors is mutable.
        // Capture the query parameters before suspending the actor.
        let captured = CKQuery(recordType: query.recordType, predicate: query.predicate)
        captured.sortDescriptors = query.sortDescriptors
        let response = try await cache.queryRecords(matching: captured, desiredKeys: desiredKeys,
                                                    resultsLimit: limit, session: session)
        try await checkLease()
        rememberReadOnly(response.matchResults.map { $0.1 })
        if let cursor = response.queryCursor {
            queryCursors.remember(cursor, binding: .init(scope: session.scope, lease: session.generation,
                                                          recordType: captured.recordType, desiredKeys: desiredKeys))
        }
        return response
    }

    public func records(continuingMatchFrom queryCursor: CKQueryOperation.Cursor,
                        desiredKeys: [CKRecord.FieldKey]? = nil,
                        resultsLimit: Int = CKQueryOperation.maximumResults) async throws ->
        (matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], queryCursor: CKQueryOperation.Cursor?) {
        try checkOpen()
        try validateProjection(desiredKeys)
        let limit = try boundedQueryLimit(resultsLimit)
        let binding = try queryCursors.require(queryCursor, scope: session.scope,
                                               lease: session.generation, desiredKeys: desiredKeys)
        let response = try await cache.queryRecords(continuingFrom: queryCursor,
                        recordType: binding.recordType, desiredKeys: desiredKeys,
                        resultsLimit: limit, session: session)
        try await checkLease()
        rememberReadOnly(response.matchResults.map { $0.1 })
        if let next = response.queryCursor { queryCursors.remember(next, binding: binding) }
        return response
    }

    public func recordZoneChanges(inZoneWith zoneID: CKRecordZone.ID, since changeToken: CKServerChangeToken?,
                                  desiredKeys: [CKRecord.FieldKey]? = nil, resultsLimit: Int? = nil) async throws ->
        (modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, Error>],
         deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool) {
        throw CacheError.notImplemented
    }

    public func recordZone(for zoneID: CKRecordZone.ID) async throws -> CKRecordZone {
        try checkOpen()
        guard sameBytes(zoneID.zoneName, session.scope.zoneName),
              sameBytes(zoneID.ownerName, session.scope.zoneOwnerName) else { throw CacheError.invalidScope }
        let zone = try await cache.recordZone(session: session)
        try await checkLease()
        return zone
    }
    public func save(_ zone: CKRecordZone) async throws -> CKRecordZone { throw CacheError.notImplemented }
    public func deleteRecordZone(withID zoneID: CKRecordZone.ID) async throws -> CKRecordZone.ID { throw CacheError.notImplemented }
    public func subscription(for subscriptionID: CKSubscription.ID) async throws -> CKSubscription { throw CacheError.notImplemented }
    public func save(_ subscription: CKSubscription) async throws -> CKSubscription { throw CacheError.notImplemented }
    public func deleteSubscription(withID subscriptionID: CKSubscription.ID) async throws -> CKSubscription.ID { throw CacheError.notImplemented }
}
