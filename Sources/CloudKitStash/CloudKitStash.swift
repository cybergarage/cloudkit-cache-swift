// SPDX-License-Identifier: Apache-2.0
import Foundation
import CloudKit

/// Actor-isolated CloudKit replica cache with opt-in durable local-first saves.
/// By default no CloudKit mutation is possible. Opt-in local saves can be
/// synchronized from the durable outbox; online-only writes are strictly fenced.
public actor CloudKitStash {
    public static let maximumBatch = 100
    public static let maximumPages = 10
    public static let maximumConcurrentExactReads = 4
    public static let maximumPendingRecords = 100
    public static let maximumSendAttempts = 3
    private let store: SQLiteStore
    private let backend: any CloudRecordBackend
    private let conflictHandler: any ConflictHandler
    private let clock: @Sendable () -> Date
    private let maxAge: TimeInterval
    private nonisolated let writeMode: LocalWriteMode
    private nonisolated let exclusiveOwner: Bool
    private nonisolated let onlineAtomicTransport: Bool
    private nonisolated let fullBatchTransport: Bool
    private var absenceProofs = Set<RecordID>()
    // An old worker retains its lock until its suspended call exits, even
    // after scope revocation. New account writes may queue locally meanwhile.
    private var syncWorker: UUID?
    private var strictRemoteWorker: UUID?
    private var automaticSession: CacheSession?
    private var automaticTask: Task<Void, Never>?
    private var automaticTaskID: UUID?
    private var automaticNeedsKick = false
    private var generation = UUID()
    private var active: CacheSession?
    private var refreshing: UUID?
    // Multiple disjoint exact reads share the existing exclusive refresh fence.
    // Other operations still observe refreshing != nil; old leases lose all reservations.
    private var exactReadWorkers: [UUID: Set<RecordID>] = [:]
    private var knownStale = Set<RecordID>()
    private var observers: [UUID: AsyncStream<CacheEvent>.Continuation] = [:]
    private var revision: UInt64 = 0

    public init(fileURL: URL, backend: any CloudRecordBackend, maxAge: TimeInterval = 300,
                writeMode: LocalWriteMode = .disabled, exclusiveOwner: Bool = false,
                conflictHandler: any ConflictHandler = RejectConflictHandler(),
                clock: @escaping @Sendable () -> Date = { .now }) throws {
        guard maxAge.isFinite, maxAge >= 0 else { throw CacheError.invalidRecord }
        if writeMode == .enabled, !(backend is any CloudWriteBackend) { throw CacheError.writesDisabled }
        self.store = try SQLiteStore(url: fileURL, exclusiveOwner: exclusiveOwner)
        self.exclusiveOwner = exclusiveOwner
        self.onlineAtomicTransport = backend is any CloudAtomicWriteBackend
        self.fullBatchTransport = backend is any CloudFullRecordBatchBackend
        self.backend = backend; self.maxAge = maxAge; self.clock = clock; self.writeMode = writeMode
        self.conflictHandler = conflictHandler
    }

    /// Invalidates any previous lease before asynchronously verifying identity.
    /// A failed/cancelled lookup never exposes persisted private records.
    public func activate(expected scope: CacheScope) async throws -> CacheSession {
        deactivate()
        try scope.validate()
        let attempt = generation
        let verified = try await backend.verifiedScope()
        try Task.checkCancellation()
        guard generation == attempt else { throw CacheError.scopeChanged }
        guard verified == scope else { throw CacheError.unverifiedScope }
        let session = CacheSession(scope: scope, generation: attempt)
        active = session
        return session
    }

    /// Call immediately on account/zone/environment change or sign-out. Old
    /// asynchronous callbacks and leases are rejected after this boundary.
    public func deactivate() {
        generation = UUID()
        active = nil
        refreshing = nil
        exactReadWorkers.removeAll()
        knownStale.removeAll()
        absenceProofs.removeAll()
        automaticSession = nil
        automaticTask?.cancel()
        automaticTask = nil
        automaticTaskID = nil
        automaticNeedsKick = false
        observers.values.forEach { $0.finish() }
        observers.removeAll()
        revision = 0
    }

    private func verify(_ session: CacheSession) throws {
        guard active == session else { throw CacheError.unverifiedScope }
    }

    private func verifyRemotely(_ session: CacheSession) async throws {
        do {
            let scope = try await backend.verifiedScope()
            try Task.checkCancellation()
            try verify(session)
            guard scope == session.scope else { throw CacheError.scopeChanged }
        } catch {
            if active == session { deactivate() }
            throw error
        }
    }

    private func lookup(_ record: CachedRecord?, checkpoint: ZoneCheckpoint?) -> CacheLookup {
        guard let record else { return .miss }
        // A complete delta verifies unchanged records as well. Use the
        // durable zone completion timestamp rather than rewriting every row
        // for a no-change refresh.
        let verifiedAt = max(record.verifiedAt, checkpoint?.lastComplete ?? record.verifiedAt)
        let effective = CachedRecord(snapshot: record.snapshot, verifiedAt: verifiedAt)
        let age = clock().timeIntervalSince(verifiedAt)
        return !(checkpoint?.requiresStaleLookup ?? false) && !knownStale.contains(record.snapshot.id) &&
            age.isFinite && age >= 0 && age <= maxAge ? .hit(effective) : .stale(effective)
    }

    /// Local-only lookup. A hit is age-based and can be stale remotely; the
    /// authoritative backend is never replaced by the cache.
    public func cachedRecord(id: RecordID, session: CacheSession) throws -> CacheLookup {
        try verify(session); try id.validate(in: session.scope)
        return lookup(try store.record(scope: session.scope, id: id), checkpoint: try store.checkpoint(scope: session.scope))
    }

    /// Bounded, keyset-paged lookup within one exact type and verified scope.
    /// A page lists cached snapshots, not a complete remote roster.
    public func cachedRecords(ofType type: String, after recordName: String? = nil,
                              limit: Int = maximumBatch, session: CacheSession) throws -> [CacheLookup] {
        try verify(session)
        guard validIdentifier(type), recordName.map(validIdentifier) ?? true else { throw CacheError.invalidIdentifier }
        guard (1...Self.maximumBatch).contains(limit) else { throw CacheError.limitExceeded }
        let checkpoint = try store.checkpoint(scope: session.scope)
        return try store.records(scope: session.scope, recordType: type, after: recordName, limit: limit).map { lookup($0, checkpoint: checkpoint) }
    }

    /// Provisional local presentation only. During an initial zone rebuild with
    /// no previous complete traversal, this reads the validated staged rows.
    /// Otherwise it reads the published cache, preserving any previous complete
    /// snapshot throughout a rebuild. A nil result NEVER proves absence.
    /// This does not create an observed version, absence witness or editable copy
    /// and does not change the ordinary cache, checkpoint or outbox.
    public func previewRecord(id: RecordID, session: CacheSession) throws -> RecordSnapshot? {
        try Task.checkCancellation()
        try verify(session); try id.validate(in: session.scope)
        return try store.previewRecord(scope: session.scope, id: id)
    }

    /// Keyset-paged provisional snapshots for presentation. Individual rows
    /// were validated before staging; the list may be incomplete or stale.
    /// Use zoneSyncStatus to distinguish an incomplete initial traversal from
    /// a previous completed snapshot. A missing row is not a deletion or
    /// authoritative absence. Never use this page as an edit or CAS witness.
    public func previewRecords(ofType type: String, after recordName: String? = nil,
                               limit: Int = maximumBatch, session: CacheSession) throws -> [RecordSnapshot] {
        try Task.checkCancellation()
        try verify(session)
        guard validIdentifier(type), recordName.map(validIdentifier) ?? true else { throw CacheError.invalidIdentifier }
        guard (1...Self.maximumBatch).contains(limit) else { throw CacheError.limitExceeded }
        return try store.previewRecords(scope: session.scope, recordType: type, after: recordName, limit: limit)
    }

    /// Update/invalidate only locally after the caller's authoritative operation
    /// was confirmed. Entire batch is atomic; no partial record may be cached.
    public func applyCommittedChanges(saved: [ConfirmedRecord], deleted: [RecordID],
                                      session: CacheSession) throws {
        try verify(session)
        guard refreshing == nil, syncWorker == nil else { throw CacheError.refreshInProgress }
        try apply(saved: saved, deleted: deleted, session: session)
        if !saved.isEmpty || !deleted.isEmpty { publish(.recordsChanged, session: session) }
    }

    private func apply(saved: [ConfirmedRecord], deleted: [RecordID], session: CacheSession) throws {
        let identifiers = try validateBatch(saved: saved, deleted: deleted, scope: session.scope, limit: Self.maximumBatch)
        let now = clock()
        guard now.timeIntervalSince1970.isFinite else { throw CacheError.invalidRecord }
        try store.apply(scope: session.scope, saved: saved.map(\.snapshot), deleted: deleted, verifiedAt: now)
        knownStale.subtract(identifiers)
        absenceProofs.subtract(identifiers)
    }

    private func validateBatch(saved: [ConfirmedRecord], deleted: [RecordID],
                               scope: CacheScope, limit: Int) throws -> Set<RecordID> {
        guard saved.count <= limit, deleted.count <= limit - saved.count else { throw CacheError.limitExceeded }
        var identifiers = Set<RecordID>()
        for record in saved {
            guard record.completeness == .complete else { throw CacheError.incompleteRecord }
            try record.snapshot.validate(in: scope)
            guard identifiers.insert(record.snapshot.id).inserted else { throw CacheError.duplicateIdentifier }
        }
        for id in deleted {
            try id.validate(in: scope)
            guard identifiers.insert(id).inserted else { throw CacheError.duplicateIdentifier }
        }
        return identifiers
    }

    private func syncStatus(_ state: ZoneCheckpoint?) -> ZoneSyncStatus {
        guard let state else { return .notSynced }
        if state.unavailable { return .unavailable(lastCompleteAt: state.lastComplete) }
        if state.mode == .rebuilding { return .rebuilding(lastCompleteAt: state.lastComplete) }
        if state.dirty { return .incomplete(lastCompleteAt: state.lastComplete) }
        guard let date = state.lastComplete else { return .stale(lastCompleteAt: nil) }
        let age = clock().timeIntervalSince(date)
        return age.isFinite && age >= 0 && age <= maxAge ? .current(lastCompleteAt: date) : .stale(lastCompleteAt: date)
    }

    /// Local state only. Current means the last zone traversal finished within
    /// maxAge, not that no remote device has changed a record since.
    public func zoneSyncStatus(session: CacheSession) throws -> ZoneSyncStatus {
        try verify(session)
        return syncStatus(try store.checkpoint(scope: session.scope))
    }

    /// Coalescible local change hints, not remote notifications. An old account
    /// stream finishes on deactivation/invalidation; requery only with a valid lease.
    public func events(session: CacheSession) throws -> AsyncStream<CacheEvent> {
        try verify(session)
        let status = try zoneSyncStatus(session: session)
        let id = UUID()
        let (stream, continuation) = AsyncStream<CacheEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        observers[id] = continuation
        continuation.yield(.init(reason: .initial, status: status, revision: revision))
        return stream
    }

    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }

    private func publish(_ reason: CacheEvent.Reason, session: CacheSession) {
        guard active == session else { return }
        revision &+= 1
        let status = (try? zoneSyncStatus(session: session)) ?? .stale(lastCompleteAt: nil)
        let event = CacheEvent(reason: reason, status: status, revision: revision)
        for continuation in observers.values { continuation.yield(event) }
    }

    private func deltaBackend() throws -> any ZoneDeltaBackend {
        guard let delta = backend as? any ZoneDeltaBackend else { throw CacheError.deltaUnsupported }
        guard validIdentifier(delta.zoneTokenFormat) else { throw CacheError.invalidToken }
        return delta
    }

    /// Explicitly restart full reconciliation without erasing the previous
    /// published records. This is also the escape hatch for a backend token
    /// format change or an invalid persisted token archive.
    public func requestFullReconciliation(session: CacheSession) throws {
        try verify(session)
        guard refreshing == nil, syncWorker == nil else { throw CacheError.refreshInProgress }
        let delta = try deltaBackend()
        absenceProofs.removeAll()
        try store.restartZone(scope: session.scope, format: delta.zoneTokenFormat, expected: nil, unavailable: false)
        publish(.statusChanged, session: session)
    }

    /// Read at most maxPages bounded pages. A full traversal is staged across
    /// calls/relaunches; only its final confirmed page publishes the new set.
    /// Incremental pages and their tokens commit in one SQLite transaction.
    /// Do not automatically retry a failed page or token expiration.
    public func refreshZone(session: CacheSession, maxPages: Int = 4,
                            pageLimit: Int = maximumBatch) async throws -> ZoneRefreshResult {
        guard syncWorker == nil else { throw CacheError.refreshInProgress }
        return try await performZoneRefresh(session: session, maxPages: maxPages, pageLimit: pageLimit)
    }

    private func performZoneRefresh(session: CacheSession, maxPages: Int,
                                    pageLimit: Int) async throws -> ZoneRefreshResult {
        try verify(session)
        absenceProofs.removeAll()
        guard (1...Self.maximumPages).contains(maxPages), (1...Self.maximumBatch).contains(pageLimit) else { throw CacheError.limitExceeded }
        guard refreshing == nil else { throw CacheError.refreshInProgress }
        let delta = try deltaBackend()
        let attempt = UUID()
        refreshing = attempt
        defer { if refreshing == attempt { refreshing = nil } }
        try await verifyRemotely(session)
        var checkpoint = try store.beginZoneRefresh(scope: session.scope, format: delta.zoneTokenFormat)
        publish(.statusChanged, session: session)
        var pages = 0
        while pages < maxPages {
            try Task.checkCancellation()
            // A scope change, signed-out account or cancellation must not
            // apply a late response. No asynchronous step occurs during commit.
            if pages > 0 { try await verifyRemotely(session) }
            let page: ZoneChangePage
            do {
                page = try await delta.fetchZoneChanges(scope: session.scope, since: checkpoint.token, limit: pageLimit)
            } catch {
                try await verifyRemotely(session)
                if let failure = error as? ZoneDeltaFailure {
                    try store.restartZone(scope: session.scope, format: delta.zoneTokenFormat, expected: checkpoint,
                                          unavailable: failure == .zoneUnavailable)
                    publish(.statusChanged, session: session)
                    return .init(outcome: failure == .tokenExpired ? .rebuildRequired : .zoneUnavailable, pagesApplied: pages)
                }
                // beginZoneRefresh already persisted dirty=true; token and
                // rows are unchanged if this page failed.
                publish(.statusChanged, session: session)
                throw error
            }
            try await verifyRemotely(session)
            try Task.checkCancellation()
            guard sameBytes(delta.zoneTokenFormat, checkpoint.format) else { throw CacheError.tokenFormatMismatch }
            let changed = try validateBatch(saved: page.modified, deleted: page.deleted, scope: session.scope, limit: pageLimit)
            if page.nextToken == checkpoint.token, page.moreComing || !changed.isEmpty { throw CacheError.stalledPage }
            let now = clock()
            guard now.timeIntervalSince1970.isFinite else { throw CacheError.invalidRecord }
            let rebuilding = checkpoint.mode == .rebuilding
            checkpoint = try store.commitZonePage(scope: session.scope, expected: checkpoint, page: page, now: now)
            pages += 1
            if !page.moreComing { knownStale.removeAll() }
            else if !rebuilding { knownStale.subtract(changed) }
            publish(rebuilding && page.moreComing ? .statusChanged : .recordsChanged, session: session)
            if !page.moreComing { return .init(outcome: .complete, pagesApplied: pages) }
        }
        return .init(outcome: .moreComing, pagesApplied: pages)
    }

    /// Refresh exactly one record. A not-found response deletes only the
    /// matching cached record after checking the account a second time.
    /// Failed fetches do not overwrite cached snapshots. No blind retries.
    nonisolated func hasFullBatchTransport() -> Bool { fullBatchTransport }

    private func beginExactRead(ids: Set<RecordID>, session: CacheSession) throws -> UUID {
        try verify(session)
        guard syncWorker == nil, automaticTask == nil,
              (refreshing == nil || !exactReadWorkers.isEmpty),
              exactReadWorkers.count < Self.maximumConcurrentExactReads,
              exactReadWorkers.values.allSatisfy({ $0.isDisjoint(with: ids) }) else {
            throw CacheError.refreshInProgress
        }
        let attempt = UUID()
        if refreshing == nil { refreshing = attempt }
        exactReadWorkers[attempt] = ids
        absenceProofs.subtract(ids)
        return attempt
    }

    private func finishExactRead(_ attempt: UUID, session: CacheSession) {
        guard exactReadWorkers.removeValue(forKey: attempt) != nil else { return }
        if exactReadWorkers.isEmpty {
            refreshing = nil
            if automaticNeedsKick, automaticTask == nil { scheduleAutomatic(session: session) }
        }
    }

    /// One native full-record batch; exact requested identity must be present
    /// in every result, including failures, before any replica write. Disjoint
    /// calls may overlap, but no other mutation/zone traversal can publish.
    func fullRecords(for ids: [RecordID], session: CacheSession) async throws -> FullRecordBatchResult {
        try verify(session)
        guard let full = backend as? any CloudFullRecordBatchBackend else { throw CacheError.notImplemented }
        guard ids.count <= Self.maximumBatch else { throw CacheError.limitExceeded }
        var distinct = Set<RecordID>()
        for id in ids {
            try id.validate(in: session.scope)
            guard distinct.insert(id).inserted else { throw CacheError.duplicateIdentifier }
        }
        if ids.isEmpty { return .init(results: [:], writable: []) }
        let attempt = try beginExactRead(ids: distinct, session: session)
        defer { finishExactRead(attempt, session: session) }
        try await verifyRemotely(session)
        let response: [CKRecord.ID: Result<CKRecord, Error>]
        do { response = try await full.fullRecords(for: ids, scope: session.scope) }
        catch {
            try await verifyRemotely(session)
            knownStale.formUnion(distinct)
            publish(.statusChanged, session: session)
            throw error
        }
        try await verifyRemotely(session)
        try Task.checkCancellation()
        do { try validateProjectedResults(response, ids: ids, scope: session.scope) }
        catch { knownStale.formUnion(distinct); publish(.statusChanged, session: session); throw error }
        var complete: [ConfirmedRecord] = [], invalidated: [RecordID] = []
        var missing = Set<RecordID>(), stale = Set<RecordID>(), writable = Set<RecordID>()
        for (key, value) in response {
            let id = RecordID(key)
            switch value {
            case .success(let record):
                // Unsupported complete native values remain readable to SDK
                // clients, but never generate incomplete cache rows or a CAS
                // witness. Remove any older disposable replica for this ID.
                do {
                    let snapshot = try RecordSnapshot(cloudKitRecord: record, completeness: .complete)
                    try snapshot.validate(in: session.scope)
                    complete.append(.init(snapshot: snapshot, completeness: .complete))
                    if snapshot.changeTag != nil { writable.insert(id) }
                } catch { invalidated.append(id) }
            case .failure(let error):
                if (error as? CKError)?.code == .unknownItem { missing.insert(id) }
                else { stale.insert(id) }
            }
        }
        do {
            // One SQLite commit for all verified complete records, exact
            // absences and disposable unsupported-row invalidations. The
            // local outbox is never changed, even when it overlaps a read.
            try apply(saved: complete, deleted: Array(missing) + invalidated, session: session)
        } catch { knownStale.formUnion(distinct); publish(.statusChanged, session: session); throw error }
        knownStale.formUnion(stale)
        for id in missing {
            if absenceProofs.count >= Self.maximumPendingRecords { _ = absenceProofs.popFirst() }
            absenceProofs.insert(id)
        }
        if !complete.isEmpty || !missing.isEmpty || !invalidated.isEmpty { publish(.recordsChanged, session: session) }
        else if !stale.isEmpty { publish(.statusChanged, session: session) }
        return .init(results: response, writable: writable)
    }

    public func refresh(id: RecordID, session: CacheSession) async throws -> RefreshResult {
        try verify(session); try id.validate(in: session.scope)
        let attempt = try beginExactRead(ids: [id], session: session)
        defer { finishExactRead(attempt, session: session) }
        try await verifyRemotely(session)
        let result: BackendRecord
        do { result = try await backend.fetchRecord(id: id, scope: session.scope) }
        catch {
            // On a failed fetch, check identity before allowing a caller to
            // keep using a previously verified stale snapshot.
            try await verifyRemotely(session)
            knownStale.insert(id)
            publish(.statusChanged, session: session)
            throw error
        }
        try await verifyRemotely(session); try Task.checkCancellation()
        switch result {
        case .record(let record):
            guard record.snapshot.id == id else { throw CacheError.invalidRecord }
            try apply(saved: [record], deleted: [], session: session)
            publish(.recordsChanged, session: session)
            guard let cached = try store.record(scope: session.scope, id: id) else { throw CacheError.corruptedStore }
            return .record(cached)
        case .confirmedMissing(let missing):
            guard missing == id else { throw CacheError.invalidRecord }
            try apply(saved: [], deleted: [id], session: session)
            // Only an exact-ID confirmed absence in the current verified
            // session can authorize a later locally queued creation.
            if absenceProofs.count >= Self.maximumPendingRecords { _ = absenceProofs.popFirst() }
            absenceProofs.insert(id)
            publish(.recordsChanged, session: session)
            return .confirmedMissing
        }
    }

    // SDK-shaped queries are native online reads, never replica writes.
    // Serialize their request/response scope checks with refresh and sync;
    // neither query errors nor incomplete result sets change cache state.
    private func onlineQueryRead<T: Sendable>(session: CacheSession,
             _ operation: (any CloudQueryBackend) async throws -> T) async throws -> T {
        try verify(session)
        guard let query = backend as? any CloudQueryBackend else { throw CacheError.notImplemented }
        guard refreshing == nil, syncWorker == nil, automaticTask == nil else { throw CacheError.refreshInProgress }
        let attempt = UUID()
        refreshing = attempt
        defer {
            if refreshing == attempt {
                refreshing = nil
                // A user-authorized queued save/opportunity while the query
                // held the read fence may have deferred its already opted-in
                // sync trigger. Resume that trigger once, not a query-driven
                // upload or polling loop.
                if automaticNeedsKick, automaticTask == nil { scheduleAutomatic(session: session) }
            }
        }
        try await verifyRemotely(session)
        let result: T
        do { result = try await operation(query) }
        catch { try await verifyRemotely(session); throw error }
        try await verifyRemotely(session)
        try Task.checkCancellation()
        return result
    }

    func queryRecords(matching query: CKQuery, desiredKeys: [CKRecord.FieldKey]?, resultsLimit: Int,
                      session: CacheSession) async throws -> NativeQueryResult {
        guard validIdentifier(query.recordType) else { throw CacheError.invalidIdentifier }
        try validateProjection(desiredKeys)
        let limit = try boundedQueryLimit(resultsLimit)
        let result = try await onlineQueryRead(session: session) { backend in
            try await backend.queryRecords(matching: query, desiredKeys: desiredKeys, resultsLimit: limit, scope: session.scope)
        }
        try validateQueryPage(result, recordType: query.recordType, limit: limit, scope: session.scope)
        return result
    }

    func queryRecords(continuingFrom cursor: CKQueryOperation.Cursor, recordType: String,
                      desiredKeys: [CKRecord.FieldKey]?, resultsLimit: Int, session: CacheSession) async throws -> NativeQueryResult {
        try validateProjection(desiredKeys)
        let limit = try boundedQueryLimit(resultsLimit)
        let result = try await onlineQueryRead(session: session) { backend in
            try await backend.queryRecords(continuingFrom: cursor, desiredKeys: desiredKeys, resultsLimit: limit, scope: session.scope)
        }
        try validateQueryPage(result, recordType: recordType, limit: limit, scope: session.scope)
        return result
    }

    func projectedRecords(for ids: [RecordID], desiredKeys: [CKRecord.FieldKey],
                          session: CacheSession) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try validateProjection(desiredKeys)
        guard ids.count <= Self.maximumBatch else { throw CacheError.limitExceeded }
        var distinct = Set<RecordID>()
        for id in ids {
            try id.validate(in: session.scope)
            guard distinct.insert(id).inserted else { throw CacheError.duplicateIdentifier }
        }
        let result = try await onlineQueryRead(session: session) { backend in
            try await backend.projectedRecords(for: ids, desiredKeys: desiredKeys, scope: session.scope)
        }
        try validateProjectedResults(result, ids: ids, scope: session.scope)
        return result
    }

    func recordZone(session: CacheSession) async throws -> CKRecordZone {
        let zone = try await onlineQueryRead(session: session) { backend in
            try await backend.fetchRecordZone(scope: session.scope)
        }
        guard sameBytes(zone.zoneID.zoneName, session.scope.zoneName),
              sameBytes(zone.zoneID.ownerName, session.scope.zoneOwnerName) else {
            throw CacheError.invalidScope
        }
        return zone
    }

    /// Erase only this verified local cache namespace, revoke its lease and
    /// invalidate pending reads. Neither CloudKit nor app-owned records change.
    public func invalidate(session: CacheSession) throws {
        try verify(session)
        deactivate()
        try store.invalidate(scope: session.scope)
    }

    // MARK: Opt-in local-first write facade core

    private func writeBackend() throws -> any CloudWriteBackend {
        guard writeMode == .enabled, let writer = backend as? any CloudWriteBackend else { throw CacheError.writesDisabled }
        return writer
    }

    /// Effective local record; queued/conflicted absolute values overlay any
    /// server replica. Existing cachedRecord remains confirmed-replica-only.
    public func record(id: RecordID, session: CacheSession) throws -> LocalRecord {
        try verify(session); try id.validate(in: session.scope)
        if let pending = try store.pendingProjection(scope: session.scope, id: id) { return .pending(pending) }
        return .confirmed(try cachedRecord(id: id, session: session))
    }

    public func records(ofType type: String, after recordName: String? = nil,
                        limit: Int = maximumBatch, session: CacheSession) throws -> [LocalRecord] {
        try verify(session)
        guard validIdentifier(type), recordName.map(validIdentifier) ?? true else { throw CacheError.invalidIdentifier }
        guard (1...Self.maximumBatch).contains(limit) else { throw CacheError.limitExceeded }
        return try store.effectiveIDs(scope: session.scope, type: type, after: recordName, limit: limit)
            .map { try record(id: $0, session: session) }
    }

    public func localWriteStatus(session: CacheSession) throws -> LocalWriteStatus {
        try verify(session)
        let counts = try store.pendingCounts(scope: session.scope)
        return .init(pendingRecords: counts.count, conflictedRecords: counts.conflicts, synchronizing: syncWorker != nil)
    }

    /// Local acceptance only. The immutable draft is durable and visible before
    /// the server acknowledges it. The app must explicitly supply a complete
    /// value and handle pending/conflict status. Existing base or exact-ID
    /// absence is required; a cache miss alone is never creation permission.
    public func save(_ draft: RecordDraft, completeness: RecordCompleteness,
                     expectation: LocalSaveExpectation? = nil, session: CacheSession) throws -> SaveReceipt {
        try verify(session); _ = try writeBackend()
        guard strictRemoteWorker == nil else { throw CacheError.refreshInProgress }
        guard completeness == .complete else { throw CacheError.incompleteRecord }
        try draft.validate(in: session.scope)
        let receipt = try store.enqueue(scope: session.scope, draft: draft, confirmedAbsent: absenceProofs.contains(draft.id), expectation: expectation)
        absenceProofs.remove(draft.id)
        publish(.recordsChanged, session: session)
        scheduleAutomatic(session: session)
        return receipt
    }

    nonisolated func requireAtomicWriteBackGroups() throws {
        guard writeMode == .enabled,onlineAtomicTransport else {throw CacheError.notImplemented}
        guard exclusiveOwner else {throw CacheError.exclusiveOwnerRequired}
    }

    /// Durable save-only group admission under the verified local lease.
    func stageAtomicGroup(saving intents:[OnlineSaveIntent],session:CacheSession,
                          conflictIntents:[RecordID:ConflictIntent] = [:],
                          unverifiedCreationIDs:Set<RecordID> = []) throws -> GroupSaveReceipt {
        try verify(session);try Task.checkCancellation()
        try requireAtomicWriteBackGroups()
        guard strictRemoteWorker == nil else {throw CacheError.refreshInProgress}
        let ids = Set(intents.map(\.draft.id))
        guard Set(conflictIntents.keys).isSubset(of:ids), unverifiedCreationIDs.isSubset(of:ids) else {throw CacheError.invalidRecord}
        let receipt = try store.enqueueGroup(scope:session.scope,intents:intents.map{
            .init(draft:$0.draft,expectation:$0.expectation,confirmedAbsent:absenceProofs.contains($0.draft.id),
                  intent:conflictIntents[$0.draft.id],allowUnverifiedCreation:unverifiedCreationIDs.contains($0.draft.id))
        })
        absenceProofs.subtract(receipt.revisions.keys)
        publish(.recordsChanged,session:session)
        scheduleAutomatic(session:session)
        return receipt
    }

    func atomicGroupStatus(_ receipt:LocalAtomicGroupReceipt,session:CacheSession) throws -> LocalAtomicGroupStatus {
        try verify(session)
        guard sameBytes(receipt.scopeKey,session.scope.storageKey),receipt.lease==session.generation else {throw CacheError.invalidScope}
        for id in receipt.memberRevisions.keys {try id.validate(in:session.scope)}
        return try store.atomicGroupStatus(scope:session.scope,receipt:receipt)
    }

    func atomicGroupReceipt(id:RecordID,revision:UUID,session:CacheSession) throws -> LocalAtomicGroupReceipt? {
        try verify(session);try id.validate(in:session.scope)
        return try store.atomicGroupReceipt(scope:session.scope,id:id,revision:revision,lease:session.generation)
    }

    func discardAtomicGroup(_ receipt:LocalAtomicGroupReceipt,session:CacheSession) throws {
        try verify(session);try Task.checkCancellation();_ = try writeBackend()
        guard sameBytes(receipt.scopeKey,session.scope.storageKey),receipt.lease==session.generation else {throw CacheError.invalidScope}
        guard syncWorker==nil,refreshing==nil else {throw CacheError.refreshInProgress}
        for id in receipt.memberRevisions.keys {try id.validate(in:session.scope)}
        try store.discardAtomicGroup(scope:session.scope,receipt:receipt)
        absenceProofs.subtract(receipt.memberRevisions.keys);knownStale.subtract(receipt.memberRevisions.keys)
        publish(.recordsChanged,session:session)
    }

    // Scoped diagnostic foundation for the later public receipt/status API.
    func groupMemberFailures(groupID:UUID,session:CacheSession) throws -> [UUID:GroupMemberFailure]? {
        try verify(session);return try store.groupMemberFailures(scope:session.scope,groupID:groupID)
    }

    /// The application must obtain explicit user consent to discard an
    /// unresolved local value. Never accepts a potentially in-flight head, and
    /// the caller must identify the exact latest revision being discarded.
    /// This is local-only; it is not a CloudKit record deletion.
    public func discardPending(id: RecordID, expectedLatestRevision: UUID, session: CacheSession) throws {
        try verify(session); _ = try writeBackend(); try id.validate(in: session.scope)
        guard syncWorker == nil, !exactReadWorkers.values.contains(where: { $0.contains(id) }) else { throw CacheError.refreshInProgress }
        try store.discardPending(scope: session.scope, id: id, expectedLatest: expectedLatestRevision)
        absenceProofs.remove(id)
        publish(.recordsChanged, session: session)
    }

    /// Online-only single-record conditional save for the strict SDK facade.
    /// It never queues or automatically retries an unknown remote outcome.
    /// A pending outbox would make strict semantics ambiguous, so reject it.
    /// The same worker fence prevents overlap with local queue synchronization.
    public func saveRemoteConfirmed(_ draft: RecordDraft, completeness: RecordCompleteness,
                                    expectation: LocalSaveExpectation, session: CacheSession) async throws -> RecordSnapshot {
        try verify(session); let writer = try writeBackend()
        guard completeness == .complete else { throw CacheError.incompleteRecord }
        try draft.validate(in: session.scope)
        guard syncWorker == nil, refreshing == nil else { throw CacheError.refreshInProgress }
        guard try store.pendingCounts(scope: session.scope).count == 0 else { throw CacheError.pendingWork }
        if case .pending = expectation { throw CacheError.pendingWork }
        try store.checkExpectation(scope: session.scope, id: draft.id, expectation: expectation, absent: absenceProofs.contains(draft.id))
        let worker = UUID()
        syncWorker = worker; strictRemoteWorker = worker
        defer {
            if syncWorker == worker { syncWorker = nil; publish(.statusChanged, session: session) }
            if strictRemoteWorker == worker { strictRemoteWorker = nil }
        }
        try await verifyRemotely(session)
        let observed = try await writer.fetchRecord(id: draft.id, scope: session.scope)
        try await verifyRemotely(session); try Task.checkCancellation()
        guard try store.pendingCounts(scope: session.scope).count == 0 else { throw CacheError.pendingWork }
        try store.checkExpectation(scope: session.scope, id: draft.id, expectation: expectation, absent: absenceProofs.contains(draft.id))
        let base: SaveBase
        switch (expectation, observed) {
        case (.absent, .confirmedMissing(let id)):
            guard id == draft.id else { throw CacheError.invalidRecord }
            base = .confirmedAbsent
        case (.confirmed(let tag), .record(let current)):
            guard current.completeness == .complete, current.snapshot.id == draft.id,
                  sameBytes(current.snapshot.recordType, draft.recordType),
                  let version = current.snapshot.changeTag, sameBytes(version, tag) else { throw CacheError.writeConflict }
            try current.snapshot.validate(in: session.scope)
            base = .existing(current.snapshot)
        default: throw CacheError.writeConflict
        }
        // Invalidate only the disposable replica before the one network
        // attempt, so crash/unknown result cannot masquerade as a fresh record.
        try store.apply(scope: session.scope, saved: [], deleted: [draft.id], verifiedAt: clock())
        absenceProofs.remove(draft.id)
        publish(.recordsChanged, session: session)
        try Task.checkCancellation()
        let confirmation = try await writer.saveRecord(.init(revision: UUID(), draft: draft, base: base), scope: session.scope)
        try await verifyRemotely(session); try Task.checkCancellation()
        let advanced: Bool
        if case .existing(let original) = base, let before = original.changeTag, let after = confirmation.snapshot.changeTag {
            advanced = !sameBytes(before, after)
        } else { advanced = confirmation.snapshot.changeTag != nil }
        guard confirmation.completeness == .complete, draft.matches(confirmation.snapshot), advanced else {
            throw CacheError.unconfirmedRemoteWrite
        }
        try apply(saved: [confirmation], deleted: [], session: session)
        publish(.recordsChanged, session: session)
        return confirmation.snapshot
    }

    nonisolated func hasOnlineAtomicTransport() -> Bool { onlineAtomicTransport }

    /// One online atomic request, never a durable queue or an automatic retry.
    /// The exclusive cache owner prevents another library connection from
    /// enqueueing while the actor is suspended in CloudKit.
    func modifyRecordsRemoteConfirmed(saving intents: [OnlineSaveIntent], deleting: [RecordID],
                                      session: CacheSession) async throws -> NativeRecordModificationResult {
        try verify(session)
        _ = try writeBackend()
        guard let writer = backend as? any CloudAtomicWriteBackend else { throw CacheError.notImplemented }
        guard exclusiveOwner else { throw CacheError.exclusiveOwnerRequired }
        guard !intents.isEmpty || !deleting.isEmpty else { throw CacheError.notImplemented }
        guard intents.count <= Self.maximumBatch, deleting.count <= Self.maximumBatch - intents.count else { throw CacheError.limitExceeded }
        var ids = Set<RecordID>()
        // Bound complete proposed values and later base metadata. JSON size is
        // deliberately conservative, not a claim about actual wire overhead.
        let encoder = JSONEncoder()
        var size = 0
        func addBytes(_ bytes: Int) throws {
            guard bytes >= 0, bytes <= 1_048_576 - size else { throw CacheError.limitExceeded }
            size += bytes
        }
        for intent in intents {
            try intent.draft.validate(in: session.scope)
            guard ids.insert(intent.draft.id).inserted else { throw CacheError.duplicateIdentifier }
            if case .pending = intent.expectation { throw CacheError.pendingWork }
            try addBytes(try encoder.encode(intent.draft).count)
        }
        for id in deleting {
            try id.validate(in: session.scope)
            guard ids.insert(id).inserted else { throw CacheError.duplicateIdentifier }
            try addBytes(try encoder.encode(id).count)
        }
        guard syncWorker == nil, refreshing == nil else { throw CacheError.refreshInProgress }
        guard try store.pendingCounts(scope: session.scope).count == 0 else { throw CacheError.pendingWork }
        for intent in intents {
            try store.checkExpectation(scope: session.scope, id: intent.draft.id, expectation: intent.expectation,
                                       absent: absenceProofs.contains(intent.draft.id))
        }
        let worker = UUID()
        var publicationFailed = false
        syncWorker = worker; strictRemoteWorker = worker
        defer {
            if syncWorker == worker { syncWorker = nil; publish(publicationFailed ? .cachePublicationFailed : .statusChanged, session: session) }
            if strictRemoteWorker == worker { strictRemoteWorker = nil }
        }
        try await verifyRemotely(session)
        guard try await writer.supportsAtomicWrites(scope: session.scope) else { throw CacheError.notImplemented }
        try await verifyRemotely(session)
        var requests: [RecordSaveRequest] = []
        for intent in intents {
            let draft = intent.draft
            let observed = try await writer.fetchRecord(id: draft.id, scope: session.scope)
            try await verifyRemotely(session)
            try store.checkExpectation(scope: session.scope, id: draft.id, expectation: intent.expectation,
                                       absent: absenceProofs.contains(draft.id))
            let base: SaveBase
            switch (intent.expectation, observed) {
            case (.absent, .confirmedMissing(let id)):
                guard id == draft.id else { throw CacheError.invalidRecord }
                base = .confirmedAbsent
            case (.confirmed(let tag), .record(let current)):
                guard current.completeness == .complete, current.snapshot.id == draft.id,
                      sameBytes(current.snapshot.recordType, draft.recordType),
                      let version = current.snapshot.changeTag, sameBytes(version, tag) else { throw CacheError.writeConflict }
                try current.snapshot.validate(in: session.scope)
                try addBytes(try encoder.encode(current.snapshot).count)
                base = .existing(current.snapshot)
            default: throw CacheError.writeConflict
            }
            requests.append(.init(revision: UUID(), draft: draft, base: base))
        }
        try writer.validatePrepared(saving: requests, deleting: deleting, scope: session.scope)
        try await verifyRemotely(session); try Task.checkCancellation()
        guard try store.pendingCounts(scope: session.scope).count == 0 else { throw CacheError.pendingWork }
        // Delete may cascade to unlisted records. Clear the disposable scope
        // including its staged rows/token; a save-only request needs just its
        // affected rows invalidated. Never erase pending/outbox data.
        if deleting.isEmpty {
            try store.apply(scope: session.scope, saved: [], deleted: intents.map { $0.draft.id }, verifiedAt: clock())
        } else {
            try store.invalidate(scope: session.scope, requireEmptyOutbox: true)
        }
        absenceProofs.removeAll()
        publish(.recordsChanged, session: session)
        try Task.checkCancellation()
        let response: NativeRecordModificationResult
        do { response = try await writer.modifyRecords(saving: requests, deleting: deleting, scope: session.scope) }
        catch {
            // Native error retained; the earlier durable invalidation means
            // neither an unknown commit nor a known rejection looks fresh.
            try await verifyRemotely(session)
            throw error
        }
        try await verifyRemotely(session)
        guard Set(response.saveResults.keys.map(RecordID.init)) == Set(intents.map { $0.draft.id }),
              Set(response.deleteResults.keys.map(RecordID.init)) == Set(deleting) else { throw CacheError.unconfirmedRemoteWrite }
        // A native atomic failure is normally thrown. Return genuine per-ID
        // failures if present, but mixed success/failure cannot be trusted as
        // a confirmed atomic result.
        let saveSuccesses = response.saveResults.values.compactMap { try? $0.get() }
        let deletionSuccesses = response.deleteResults.values.reduce(0) { count, result in
            if case .success = result { return count + 1 }; return count
        }
        let total = intents.count + deleting.count
        let success = saveSuccesses.count + deletionSuccesses
        if success == 0 { return response }
        guard success == total else { throw CacheError.unconfirmedRemoteWrite }
        var complete: [ConfirmedRecord] = []
        var cachePublicationPossible = true
        for request in requests {
            guard let result = response.saveResults[request.draft.id.cloudKitID], case .success(let record) = result,
                  RecordID(record.recordID) == request.draft.id,
                  sameBytes(record.recordType, request.draft.recordType) else { throw CacheError.unconfirmedRemoteWrite }
            // The native record is the authoritative returned object. If it
            // cannot be represented completely, leave the disposable replica
            // invalidated rather than converting a success into a failed write.
            if let snapshot = try? RecordSnapshot(cloudKitRecord: record, completeness: .complete),
               snapshot.changeTag != nil {
                complete.append(.init(snapshot: snapshot, completeness: .complete))
            } else { cachePublicationPossible = false }
        }
        if cachePublicationPossible {
            do { try apply(saved: complete, deleted: deleting, session: session); publish(.recordsChanged, session: session) }
            catch { publicationFailed = true }
        } else { publicationFailed = true }
        return response
    }

    private enum Reconciliation {
        case acknowledge(RecordSnapshot)
        case send(SaveBase)
        case conflict(WriteConflict)
    }

    private func reconcile(_ head: OutboxHead, remote: BackendRecord, scope: CacheScope) throws -> Reconciliation {
        let draft = head.mutation.draft
        switch remote {
        case .confirmedMissing(let id):
            guard id == draft.id else { throw CacheError.invalidRecord }
            switch head.base {
            case .existing: return .conflict(.remoteDeleted)
            case .confirmedAbsent:
                // After an attempted creation, missing could mean it was
                // committed and later deleted. Never create again silently.
                return head.state == .queued ? .send(.confirmedAbsent) : .conflict(.ambiguousCreationMissing)
            }
        case .record(let current):
            guard current.completeness == .complete else { throw CacheError.incompleteRecord }
            let snapshot = current.snapshot
            try snapshot.validate(in: scope)
            guard snapshot.id == draft.id else { throw CacheError.invalidRecord }
            guard sameBytes(snapshot.recordType, draft.recordType), let tag = snapshot.changeTag else {
                return .conflict(.serverChanged)
            }
            switch head.base {
            case .confirmedAbsent:
                // A never-sent create may not claim another device's record,
                // even if its value happens to match.
                if head.state == .reconciling, draft.matches(snapshot) { return .acknowledge(snapshot) }
                return .conflict(.recordAlreadyExists)
            case .existing(let original):
                // Observed absolute intent is fulfilled, even if an equivalent
                // value was written by another device. Not exactly-once proof.
                if draft.matches(snapshot) { return .acknowledge(snapshot) }
                guard let baseTag = original.changeTag, sameBytes(baseTag, tag),
                      RecordDraft(snapshot: original).matches(snapshot) else { return .conflict(.serverChanged) }
                // Same tag and complete fields. Use verified current native
                // system metadata, including migration from old v1/v2 cache rows.
                return .send(.existing(snapshot))
            }
        }
    }

    private func acknowledge(_ head: OutboxHead, snapshot: RecordSnapshot, session: CacheSession) throws {
        let draft = head.mutation.draft
        guard draft.matches(snapshot), snapshot.changeTag != nil else { throw CacheError.invalidRecord }
        try snapshot.validate(in: session.scope)
        let now = clock()
        guard now.timeIntervalSince1970.isFinite else { throw CacheError.invalidRecord }
        try store.acknowledge(scope: session.scope, id: draft.id, revision: head.mutation.revision,
                              snapshot: snapshot, now: now)
        knownStale.remove(draft.id)
        absenceProofs.remove(draft.id)
        publish(.recordsChanged, session: session)
    }

    private enum AtomicGroupSyncStep {
        case acknowledged(Int)
        case resolved
        case conflict(Int)
        case deferred
    }

    private func persistGroupConflict(_ group:DurableWriteGroup,reason:WriteConflict,
                                      failures:[UUID:GroupMemberFailure]?=nil,session:CacheSession) throws -> AtomicGroupSyncStep {
        try verify(session)
        try store.markGroupConflict(scope:session.scope,groupID:group.id,reason:reason,failures:failures,expected:group)
        publish(.recordsChanged,session:session)
        return .conflict(group.members.count)
    }

    /// Read the complete group before invoking application code. No cache
    /// projections or partial remote answers are used as merge ancestors.
    private func authoritativeGroup(_ group:DurableWriteGroup,transport:any CloudAtomicWriteBackend,
                                    session:CacheSession) async throws -> [RecordID:SaveBase]? {
        var result:[RecordID:SaveBase]=[:]
        for member in group.members {
            let draft=member.mutation.draft
            try await verifyRemotely(session)
            let answer:BackendRecord
            do {answer=try await transport.fetchRecord(id:draft.id,scope:session.scope)}
            catch {try await verifyRemotely(session);return nil}
            try await verifyRemotely(session);try Task.checkCancellation()
            switch answer {
            case .confirmedMissing(let id):
                guard id==draft.id else {throw CacheError.invalidRecord}
                result[id] = .confirmedAbsent
            case .record(let current):
                guard current.completeness == .complete,current.snapshot.id==draft.id,
                      current.snapshot.changeTag != nil else {return nil}
                try current.snapshot.validate(in:session.scope)
                result[draft.id] = .existing(current.snapshot)
            }
        }
        return result
    }

    /// Only a never-dispatched mismatch or a definitive atomic rejection may
    /// enter this function. An uncertain response never invokes a handler.
    private func resolveGroup(_ group:DurableWriteGroup,server:[RecordID:SaveBase],
                              reason:WriteConflict,failures:[UUID:GroupMemberFailure]?=nil,
                              safeCreation:Bool=false,session:CacheSession) throws -> AtomicGroupSyncStep {
        let ids=Set(group.members.map{ $0.mutation.draft.id })
        guard ids==Set(server.keys), (group.mergeAttempts ?? 0) < Self.maximumSendAttempts else {
            return try persistGroupConflict(group,reason:.retryLimit,session:session)
        }
        let context=ConflictContext(members:group.members.map { member in
            ConflictMember(id:member.mutation.draft.id,base:member.effectiveAncestor,
                            ours:member.mutation.draft,theirs:ConflictAncestor(server[member.mutation.draft.id]!),
                            intent:member.intent)
        })
        let resolution:ConflictResolution
        if safeCreation {resolution = .merged(group.members.map(\.mutation.draft))}
        else {
            do {resolution=try conflictHandler.merge(context)}
            catch {return try persistGroupConflict(group,reason:reason,failures:failures,session:session)}
        }
        try verify(session)
        switch resolution {
        case .unresolved:
            return try persistGroupConflict(group,reason:reason,failures:failures,session:session)
        case .merged(let drafts):
            guard drafts.count==ids.count,Set(drafts.map(\.id))==ids else {
                return try persistGroupConflict(group,reason:reason,failures:failures,session:session)
            }
            do {
                let types=Dictionary(uniqueKeysWithValues:group.members.map {($0.mutation.draft.id,$0.mutation.draft.recordType)})
                for draft in drafts {
                    try draft.validate(in:session.scope)
                    guard let type=types[draft.id],sameBytes(type,draft.recordType) else {throw CacheError.invalidRecord}
                    if case .existing(let remote)? = server[draft.id],!sameBytes(remote.recordType,type) {throw CacheError.invalidRecord}
                }
                try store.rebaseGroup(scope:session.scope,expected:group,merged:drafts,server:server)
            } catch CacheError.outboxChanged {throw CacheError.outboxChanged}
            catch {return try persistGroupConflict(group,reason:reason,failures:failures,session:session)}
        case .useServer:
            do {try store.useServerGroup(scope:session.scope,expected:group,server:server,now:clock())}
            catch CacheError.outboxChanged {throw CacheError.outboxChanged}
            catch {return try persistGroupConflict(group,reason:reason,failures:failures,session:session)}
        }
        knownStale.subtract(ids);absenceProofs.subtract(ids)
        publish(.recordsChanged,session:session)
        return .resolved
    }

    /// Exact, complete original-base comparison. No shortcut for a member
    /// whose desired value happens to match: it may be an unchanged CAS fence.
    private func syncAtomicGroup(_ group:DurableWriteGroup,session:CacheSession) async throws -> AtomicGroupSyncStep {
        guard group.members.count > 1,group.ready else {throw CacheError.corruptedStore}
        guard exclusiveOwner else {throw CacheError.exclusiveOwnerRequired}
        guard let transport=backend as? any CloudAtomicWriteBackend else {return .deferred}
        try await verifyRemotely(session)
        let atomic:Bool
        do {atomic=try await transport.supportsAtomicWrites(scope:session.scope)}
        catch {try await verifyRemotely(session);return .deferred}
        try await verifyRemotely(session)
        guard atomic else {return try persistGroupConflict(group,reason:.unsupportedBase,session:session)}
        guard let server=try await authoritativeGroup(group,transport:transport,session:session) else {return .deferred}
        var requests:[RecordSaveRequest]=[],failures:[UUID:GroupMemberFailure]=[:]
        var provenUnchangedMutation=false,unverifiedCreation=false,dependencyDivergence=false
        for member in group.members {
            let mutation=member.mutation,draft=mutation.draft
            guard let remote=server[draft.id] else {throw CacheError.corruptedStore}
            switch member.base {
            case .unverifiedCreation:
                unverifiedCreation=true
                if case .existing = remote {failures[mutation.revision] = .conflict(.recordAlreadyExists)}
                continue
            case .after: throw CacheError.corruptedStore
            case .confirmed(let original):
                if member.effectiveAncestor != ConflictAncestor(original) {dependencyDivergence=true}
                switch (original,remote) {
                case (.confirmedAbsent,.confirmedAbsent): break
                case (.confirmedAbsent,.existing): failures[mutation.revision] = .conflict(.recordAlreadyExists);continue
                case (.existing,.confirmedAbsent): failures[mutation.revision] = .conflict(.remoteDeleted);continue
                case (.existing(let base),.existing(let snapshot)):
                    guard sameBytes(snapshot.recordType,draft.recordType),let oldTag=base.changeTag,
                          let currentTag=snapshot.changeTag,sameBytes(oldTag,currentTag),RecordDraft(snapshot:base).matches(snapshot) else {
                        failures[mutation.revision] = .conflict(.serverChanged);continue
                    }
                    if !draft.matches(base) {provenUnchangedMutation=true}
                }
                requests.append(.init(revision:mutation.revision,draft:draft,base:remote))
            }
        }
        try await verifyRemotely(session)
        if !failures.isEmpty || unverifiedCreation || dependencyDivergence {
            for member in group.members where failures[member.mutation.revision] == nil {failures[member.mutation.revision] = .abortedPeer}
            if group.state == .reconciling {
                return try persistGroupConflict(group,reason:.ambiguousGroupOutcome,failures:failures,session:session)
            }
            let safeCreation=unverifiedCreation && !dependencyDivergence && failures.values.allSatisfy { $0 == .abortedPeer }
            return try resolveGroup(group,server:server,reason:.conditionalSaveRejected,failures:failures,safeCreation:safeCreation,session:session)
        }
        guard requests.count == group.members.count else {throw CacheError.corruptedStore}
        if group.state == .reconciling && (!provenUnchangedMutation || !(conflictHandler is RejectConflictHandler)) {
            // Even equivalent current values are not proof of our exact
            // operation's causal ACK. All-create absent is also ambiguous;
            // never resurrect a record after uncertain creation/deletion.
            return try persistGroupConflict(group,reason:.ambiguousGroupOutcome,session:session)
        }
        if group.attempts >= Self.maximumSendAttempts {return try persistGroupConflict(group,reason:.retryLimit,session:session)}
        // Exact bounded request materialization; no writes or local attempted
        // state until every member/base is supported. Count includes the
        // actual verified preflight metadata, not just the admitted drafts.
        let encoder=JSONEncoder();var encodedBytes=0
        for request in requests {
            let size=try encoder.encode(request.draft).count + encoder.encode(request.base).count
            guard size <= SQLiteStore.maximumPayload - encodedBytes else {return try persistGroupConflict(group,reason:.unsupportedBase,session:session)}
            encodedBytes += size
        }
        do {try transport.validatePrepared(saving:requests,deleting:[],scope:session.scope)}
        catch {return try persistGroupConflict(group,reason:.unsupportedBase,session:session)}
        try await verifyRemotely(session);try Task.checkCancellation()
        let marked:[RecordSaveRequest]
        do {marked=try store.markGroupAttempt(scope:session.scope,groupID:group.id,expected:group)}
        catch CacheError.limitExceeded {return try persistGroupConflict(group,reason:.unsupportedBase,session:session)}
        guard marked.map(\.revision)==requests.map(\.revision) else {throw CacheError.outboxChanged}
        var attempted=group;attempted.state = .reconciling;attempted.attempts += 1
        publish(.recordsChanged,session:session)
        let outcome:AtomicGroupCommitResult
        do {
            try Task.checkCancellation()
            outcome=try await transport.commitGroup(saving:requests,scope:session.scope)
        } catch {
            try await verifyRemotely(session)
            // Unknown (including malformed native outcome). Attempted group
            // remains durable. No automatic retry in this invocation.
            return .deferred
        }
        try await verifyRemotely(session);try Task.checkCancellation()
        switch outcome {
        case .rejected(let causes):
            let byID=Dictionary(uniqueKeysWithValues:group.members.map{($0.mutation.draft.id,$0.mutation.revision)})
            guard Set(causes.keys).isSubset(of:Set(byID.keys)),causes.isEmpty || causes.values.contains(where:{if case .conflict=$0{return true};return false}) else {return .deferred}
            let exact=Dictionary(uniqueKeysWithValues:causes.map{(byID[$0.key]!,$0.value)})
            if conflictHandler is RejectConflictHandler {
                return try persistGroupConflict(attempted,reason:.conditionalSaveRejected,failures:exact.isEmpty ? nil : exact,session:session)
            }
            guard let current=try await authoritativeGroup(attempted,transport:transport,session:session) else {
                return try persistGroupConflict(attempted,reason:.conditionalSaveRejected,failures:exact.isEmpty ? nil : exact,session:session)
            }
            return try resolveGroup(attempted,server:current,reason:.conditionalSaveRejected,failures:exact.isEmpty ? nil : exact,session:session)
        case .committed(let confirmations):
            do {try validateAtomicGroupAcknowledgement(confirmations,requests:requests,scope:session.scope)}
            catch {return .deferred}
            try verify(session)
            try store.acknowledgeGroup(scope:session.scope,groupID:group.id,snapshots:confirmations.map(\.snapshot),now:clock(),expected:attempted)
            knownStale.subtract(requests.map(\.draft.id));absenceProofs.subtract(requests.map(\.draft.id))
            publish(.recordsChanged,session:session)
            return .acknowledged(group.members.count)
        }
    }

    /// One bounded in-app coordinator owns both outbound and inbound work.
    /// A transport failure leaves the attempted revision durable; the next
    /// trigger reconciles by read before any conditional resend.
    public func synchronize(session: CacheSession, maxMutations: Int = 10,
                            maxPages: Int = 4, pageLimit: Int = maximumBatch) async throws -> LocalSyncResult {
        try verify(session)
        let writer = try writeBackend()
        guard (1...Self.maximumBatch).contains(maxMutations),
              (1...Self.maximumPages).contains(maxPages), (1...Self.maximumBatch).contains(pageLimit) else { throw CacheError.limitExceeded }
        guard syncWorker == nil, refreshing == nil else { throw CacheError.refreshInProgress }
        let attempt = UUID()
        var allowFollowup = false
        syncWorker = attempt
        defer {
            if syncWorker == attempt {
                syncWorker = nil
                publish(.statusChanged, session: session)
                if let new = automaticSession, active == new, automaticNeedsKick,
                   automaticTask == nil, new != session || allowFollowup {
                    scheduleAutomatic(session: new)
                }
            }
        }
        publish(.statusChanged, session: session)
        try await verifyRemotely(session)
        var announced = 0, conflicts = 0
        for _ in 0..<maxMutations {
            try Task.checkCancellation()
            try verify(session)
            guard let ready = try store.nextReadyGroup(scope:session.scope) else { break }
            if ready.members.count > 1 {
                switch try await syncAtomicGroup(ready,session:session) {
                case .acknowledged(let count): announced += count
                case .resolved: break
                case .conflict(let count): conflicts += count
                case .deferred: return .init(outcome:.deferred,acknowledged:announced,conflicts:conflicts,zone:nil)
                }
                continue
            }
            guard let entry = try store.nextPending(scope: session.scope) else { throw CacheError.corruptedStore }
            let head = entry.head, draft = head.mutation.draft, id = draft.id, mutationID = head.mutation.revision
            try await verifyRemotely(session)
            let remote: BackendRecord
            do { remote = try await writer.fetchRecord(id: id, scope: session.scope) }
            catch {
                try await verifyRemotely(session)
                return .init(outcome: .deferred, acknowledged: announced, conflicts: conflicts, zone: nil)
            }
            try await verifyRemotely(session); try Task.checkCancellation()
            var decision = try reconcile(head, remote: remote, scope: session.scope)
            if case .acknowledge(let converged) = decision,
               try store.requiresCausalAck(scope:session.scope,revision:mutationID) {
                // A dependent atomic group needs the precise predecessor ACK,
                // not standalone singleton value convergence. A never-sent
                // unchanged exact base still receives a real CAS save.
                if head.state == .queued, case .existing(let base)=head.base,
                   let oldTag=base.changeTag, let tag=converged.changeTag,
                   sameBytes(oldTag,tag), RecordDraft(snapshot:base).matches(converged) {
                    decision = .send(.existing(converged))
                } else {
                    decision = .conflict(head.state == .reconciling ? .ambiguousGroupOutcome : .conditionalSaveRejected)
                }
            }
            do {
                switch decision {
                case .acknowledge(let snapshot):
                    try acknowledge(head, snapshot: snapshot, session: session)
                    announced += 1
                case .conflict(let reason):
                    try store.markConflict(scope: session.scope, id: id, revision: mutationID, reason: reason)
                    conflicts += 1
                    publish(.recordsChanged, session: session)
                case .send(let verifiedBase):
                    if head.attempts >= Self.maximumSendAttempts {
                        try store.markConflict(scope: session.scope, id: id, revision: mutationID, reason: .retryLimit)
                        conflicts += 1
                        publish(.recordsChanged, session: session)
                        continue
                    }
                    // Persist attempted state before crossing the network.
                    // A replaced, never-dispatched A fails this exact-head CAS.
                    let marked = try store.markAttempt(scope: session.scope, id: id, revision: mutationID)
                    publish(.recordsChanged, session: session)
                    let request = RecordSaveRequest(revision: marked.revision, draft: marked.draft, base: verifiedBase)
                    let confirmation: ConfirmedRecord
                    do {
                        try Task.checkCancellation()
                        confirmation = try await writer.saveRecord(request, scope: session.scope)
                    } catch {
                        try await verifyRemotely(session)
                        if let failure = error as? WriteBackendFailure {
                            let reason: WriteConflict = failure == .conflict ? .conditionalSaveRejected : .unsupportedBase
                            try store.markConflict(scope: session.scope, id: id, revision: mutationID, reason: reason)
                            conflicts += 1
                            publish(.recordsChanged, session: session)
                            continue
                        }
                        // Unknown transport/ack outcome. No blind resend.
                        return .init(outcome: .deferred, acknowledged: announced, conflicts: conflicts, zone: nil)
                    }
                    try await verifyRemotely(session); try Task.checkCancellation()
                    let advanced: Bool
                    if case .existing(let base) = request.base, let before = base.changeTag,
                       let after = confirmation.snapshot.changeTag { advanced = !sameBytes(before, after) }
                    else { advanced = confirmation.snapshot.changeTag != nil }
                    guard confirmation.completeness == .complete, draft.matches(confirmation.snapshot),
                          advanced else {
                        // Response cannot prove exact intended value. Preserve
                        // attempted state for read-back on the next trigger.
                        return .init(outcome: .deferred, acknowledged: announced, conflicts: conflicts, zone: nil)
                    }
                    try acknowledge(head, snapshot: confirmation.snapshot, session: session)
                    announced += 1
                }
            } catch CacheError.outboxChanged {
                // A queued absolute value was superseded during a preflight.
                // Never send that obsolete revision. Read next within budget.
                continue
            }
        }
        try await verifyRemotely(session)
        var zone: ZoneRefreshResult?
        if backend is any ZoneDeltaBackend {
            // The same worker owns the read checkpoint; no dual sync engine.
            zone = try await performZoneRefresh(session: session, maxPages: maxPages, pageLimit: pageLimit)
        }
        let counts = try store.pendingCounts(scope: session.scope)
        let outcome: LocalSyncResult.Outcome
        if counts.count > counts.conflicts || zone?.outcome == .moreComing { outcome = .morePending }
        else if counts.conflicts > 0 { outcome = .conflicts }
        else if let zone, zone.outcome != .complete { outcome = .deferred }
        else { outcome = .complete }
        allowFollowup = outcome != .deferred
        return .init(outcome: outcome, acknowledged: announced, conflicts: conflicts, zone: zone)
    }

    /// Explicit opt-in for this verified lease only. Merely activating an
    /// account never uploads its durable previous work. In-process save and
    /// caller-provided foreground/reconnect/push triggers may run one bounded
    /// synchronization pass. No polling or OS background guarantee.
    public func setAutomaticSynchronization(_ enabled: Bool, session: CacheSession) throws {
        try verify(session); _ = try writeBackend()
        if enabled {
            automaticSession = session
            scheduleAutomatic(session: session)
        } else {
            automaticSession = nil
            automaticTask?.cancel()
            automaticTask = nil
            automaticTaskID = nil
            automaticNeedsKick = false
        }
    }

    public func notifySynchronizationOpportunity(session: CacheSession) throws {
        try verify(session); _ = try writeBackend()
        scheduleAutomatic(session: session)
    }

    private func scheduleAutomatic(session: CacheSession) {
        guard active == session, automaticSession == session else { return }
        guard automaticTask == nil, syncWorker == nil, refreshing == nil else {
            automaticNeedsKick = true
            return
        }
        automaticNeedsKick = false
        let id = UUID()
        automaticTaskID = id
        automaticTask = Task { [weak self] in await self?.runAutomatic(session: session, id: id) }
    }

    private func runAutomatic(session: CacheSession, id: UUID) async {
        var followAfterProgress = false
        if automaticTaskID == id, active == session, automaticSession == session,
           let result = try? await synchronize(session: session) {
            if result.outcome != .deferred, let counts = try? store.pendingCounts(scope: session.scope) {
                // At most one follow-up for actual queued work. A zone-only
                // pagination result never starts an unbounded automatic loop.
                followAfterProgress = counts.count > counts.conflicts &&
                    (result.acknowledged > 0 || automaticNeedsKick)
            }
        }
        guard automaticTaskID == id else { return }
        automaticTask = nil; automaticTaskID = nil
        // Only follow up after demonstrated progress. Offline/error outcome
        // waits for the next explicit/reconnect opportunity; no spin/retry loop.
        automaticNeedsKick = false
        if followAfterProgress { scheduleAutomatic(session: session) }
    }

}
