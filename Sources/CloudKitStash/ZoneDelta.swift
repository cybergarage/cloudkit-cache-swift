// SPDX-License-Identifier: Apache-2.0
import Foundation

/// An opaque backend-specific record-zone token, not a database-change token.
/// The format identifier is persisted separately and must match the backend.
public struct ZoneChangeToken: Equatable, Sendable {
    public static let maximumBytes = 262_144
    public let data: Data

    public init(data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { throw CacheError.invalidToken }
        self.data = data
    }
}

/// A page must describe successful complete record reads and authoritative
/// exact-ID deletions. Any per-record error is a failed page, not an empty
/// page. Backend implementations must not filter unsupported records.
public struct ZoneChangePage: Equatable, Sendable {
    public let modified: [ConfirmedRecord]
    public let deleted: [RecordID]
    public let nextToken: ZoneChangeToken
    public let moreComing: Bool

    public init(modified: [ConfirmedRecord], deleted: [RecordID], nextToken: ZoneChangeToken, moreComing: Bool) {
        self.modified = modified; self.deleted = deleted
        self.nextToken = nextToken; self.moreComing = moreComing
    }
}

public enum ZoneDeltaFailure: Error, Equatable, Sendable {
    case tokenExpired
    case zoneUnavailable
}

/// A read-only backend that supports complete custom-zone change traversal.
/// A nil token starts a full traversal, whose final successful page must
/// establish the complete currently existing record set. Never advance a
/// token past omitted/unsupported/failed records.
public protocol ZoneDeltaBackend: CloudRecordBackend {
    var zoneTokenFormat: String { get }
    func fetchZoneChanges(scope: CacheScope, since token: ZoneChangeToken?, limit: Int) async throws -> ZoneChangePage
}

public enum ZoneSyncStatus: Equatable, Sendable {
    case notSynced
    case rebuilding(lastCompleteAt: Date?)
    case incomplete(lastCompleteAt: Date?)
    case current(lastCompleteAt: Date)
    case stale(lastCompleteAt: Date?)
    case unavailable(lastCompleteAt: Date?)
}

public struct ZoneRefreshResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case complete
        case moreComing
        /// Token expired; old data is retained as stale. A subsequent explicit
        /// refresh starts a fresh full reconciliation.
        case rebuildRequired
        /// No authoritative traversal of this zone is currently possible.
        /// Nothing is deleted; the library never recreates a CloudKit zone.
        case zoneUnavailable
    }
    public let outcome: Outcome
    public let pagesApplied: Int
}

/// A bounded, coalescible local notification. Consumers requery the same
/// session; no record content, raw account or token is exposed here.
public struct CacheEvent: Equatable, Sendable {
    public enum Reason: Equatable, Sendable { case initial, statusChanged, recordsChanged, cachePublicationFailed }
    public let reason: Reason
    public let status: ZoneSyncStatus
    public let revision: UInt64
}

struct ZoneCheckpoint: Equatable {
    enum Mode: Int64 { case rebuilding = 0, incremental = 1 }
    let format: String
    let token: ZoneChangeToken?
    let mode: Mode
    let dirty: Bool
    let unavailable: Bool
    let lastComplete: Date?
    let version: UUID

    var requiresStaleLookup: Bool { mode == .rebuilding || dirty || unavailable }
}
