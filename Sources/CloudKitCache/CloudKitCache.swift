// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Actor-isolated, persistent read-only CloudKit snapshot cache. Mutations in
/// this API affect only the local SQLite cache, never CloudKit.
public actor CloudKitCache {
    public static let maximumBatch = 100
    private let store: SQLiteStore
    private let backend: any CloudRecordBackend
    private let clock: @Sendable () -> Date
    private let maxAge: TimeInterval
    private var generation = UUID()
    private var active: CacheSession?
    private var refreshing: UUID?
    private var knownStale = Set<RecordID>()

    public init(fileURL: URL, backend: any CloudRecordBackend, maxAge: TimeInterval = 300,
                clock: @escaping @Sendable () -> Date = { .now }) throws {
        guard maxAge.isFinite, maxAge >= 0 else { throw CacheError.invalidRecord }
        self.store = try SQLiteStore(url: fileURL)
        self.backend = backend; self.maxAge = maxAge; self.clock = clock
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
        knownStale.removeAll()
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

    private func lookup(_ record: CachedRecord?) -> CacheLookup {
        guard let record else { return .miss }
        let age = clock().timeIntervalSince(record.verifiedAt)
        return !knownStale.contains(record.snapshot.id) && age.isFinite && age >= 0 && age <= maxAge ? .hit(record) : .stale(record)
    }

    /// Local-only lookup. A hit is age-based and can be stale remotely; the
    /// authoritative backend is never replaced by the cache.
    public func cachedRecord(id: RecordID, session: CacheSession) throws -> CacheLookup {
        try verify(session); try id.validate(in: session.scope)
        return lookup(try store.record(scope: session.scope, id: id))
    }

    /// Bounded, keyset-paged lookup within one exact type and verified scope.
    /// A page lists cached snapshots, not a complete remote roster.
    public func cachedRecords(ofType type: String, after recordName: String? = nil,
                              limit: Int = maximumBatch, session: CacheSession) throws -> [CacheLookup] {
        try verify(session)
        guard validIdentifier(type), recordName.map(validIdentifier) ?? true else { throw CacheError.invalidIdentifier }
        guard (1...Self.maximumBatch).contains(limit) else { throw CacheError.limitExceeded }
        return try store.records(scope: session.scope, recordType: type, after: recordName, limit: limit).map { lookup($0) }
    }

    /// Update/invalidate only locally after the caller's authoritative operation
    /// was confirmed. Entire batch is atomic; no partial record may be cached.
    public func applyCommittedChanges(saved: [ConfirmedRecord], deleted: [RecordID],
                                      session: CacheSession) throws {
        try verify(session)
        guard refreshing == nil else { throw CacheError.refreshInProgress }
        try apply(saved: saved, deleted: deleted, session: session)
    }

    private func apply(saved: [ConfirmedRecord], deleted: [RecordID], session: CacheSession) throws {
        guard saved.count <= Self.maximumBatch, deleted.count <= Self.maximumBatch - saved.count else { throw CacheError.limitExceeded }
        var identifiers = Set<RecordID>()
        for record in saved {
            guard record.completeness == .complete else { throw CacheError.incompleteRecord }
            try record.snapshot.validate(in: session.scope)
            guard identifiers.insert(record.snapshot.id).inserted else { throw CacheError.duplicateIdentifier }
        }
        for id in deleted {
            try id.validate(in: session.scope)
            guard identifiers.insert(id).inserted else { throw CacheError.duplicateIdentifier }
        }
        let now = clock()
        guard now.timeIntervalSince1970.isFinite else { throw CacheError.invalidRecord }
        try store.apply(scope: session.scope, saved: saved.map(\.snapshot), deleted: deleted, verifiedAt: now)
        knownStale.subtract(identifiers)
    }

    /// Refresh exactly one record. A not-found response deletes only the
    /// matching cached record after checking the account a second time.
    /// Failed fetches do not overwrite cached snapshots. No blind retries.
    public func refresh(id: RecordID, session: CacheSession) async throws -> RefreshResult {
        try verify(session); try id.validate(in: session.scope)
        guard refreshing == nil else { throw CacheError.refreshInProgress }
        let attempt = UUID()
        refreshing = attempt
        defer { if refreshing == attempt { refreshing = nil } }
        try await verifyRemotely(session)
        let result: BackendRecord
        do { result = try await backend.fetchRecord(id: id, scope: session.scope) }
        catch {
            // On a failed fetch, check identity before allowing a caller to
            // keep using a previously verified stale snapshot.
            try await verifyRemotely(session)
            knownStale.insert(id)
            throw error
        }
        try await verifyRemotely(session); try Task.checkCancellation()
        switch result {
        case .record(let record):
            guard record.snapshot.id == id else { throw CacheError.invalidRecord }
            try apply(saved: [record], deleted: [], session: session)
            guard let cached = try store.record(scope: session.scope, id: id) else { throw CacheError.corruptedStore }
            return .record(cached)
        case .confirmedMissing(let missing):
            guard missing == id else { throw CacheError.invalidRecord }
            try apply(saved: [], deleted: [id], session: session)
            return .confirmedMissing
        }
    }

    /// Erase only this verified local cache namespace, revoke its lease and
    /// invalidate pending reads. Neither CloudKit nor app-owned records change.
    public func invalidate(session: CacheSession) throws {
        try verify(session)
        deactivate()
        try store.invalidate(scope: session.scope)
    }
}
