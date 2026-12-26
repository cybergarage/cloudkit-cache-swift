// SPDX-License-Identifier: Apache-2.0
import CloudKit
import CoreFoundation
import CryptoKit
import Foundation

public enum CacheError: Error, Equatable, Sendable {
    case invalidScope, unverifiedScope, scopeChanged, invalidIdentifier
    case incompleteRecord, unsupportedField(String), invalidRecord, duplicateIdentifier
    case limitExceeded, refreshInProgress, insecureFile, incompatibleStore, corruptedStore
    case deltaUnsupported, invalidToken, tokenFormatMismatch, checkpointChanged, stalledPage
    case writesDisabled, unsupportedWrite, unverifiedWriteBase, outboxChanged, pendingWork, writeConflict
    case notImplemented, cacheMiss, staleLocalRevision, unverifiableSystemFields, unconfirmedRemoteWrite
    case databaseFailure(Int32), storeInUse, exclusiveOwnerRequired, invalidQueryCursor
}

public enum CloudEnvironment: String, Codable, Sendable { case development, production }
public enum CloudDatabase: String, Codable, Sendable { case `private` }

/// A caller's verified private CloudKit identity and exact custom-zone namespace.
/// Account identity is sensitive; do not log this value.
public struct CacheScope: Hashable, Codable, Sendable {
    public let container: String
    public let environment: CloudEnvironment
    public let database: CloudDatabase
    public let accountRecordName: String
    public let zoneName: String
    public let zoneOwnerName: String

    public init(container: String, environment: CloudEnvironment, accountRecordName: String,
                zoneName: String, zoneOwnerName: String) throws {
        guard [container, accountRecordName, zoneName, zoneOwnerName].allSatisfy(validIdentifier),
              !sameBytes(zoneName, CKRecordZone.default().zoneID.zoneName) else { throw CacheError.invalidScope }
        self.container = container; self.environment = environment; database = .private
        self.accountRecordName = accountRecordName; self.zoneName = zoneName; self.zoneOwnerName = zoneOwnerName
    }

    func validate() throws {
        _ = try Self(container: container, environment: environment, accountRecordName: accountRecordName,
                     zoneName: zoneName, zoneOwnerName: zoneOwnerName)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        zip(lhs.components, rhs.components).allSatisfy { sameBytes($0.0, $0.1) }
    }

    public func hash(into hasher: inout Hasher) {
        for part in components { hasher.combine(Data(part.utf8)) }
    }

    private var components: [String] {
        [container, environment.rawValue, database.rawValue, accountRecordName, zoneName, zoneOwnerName]
    }

    var storageKey: String {
        let parts = components
        let framed = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(framed.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

func sameBytes(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

func validIdentifier(_ string: String) -> Bool {
    !string.isEmpty && string.utf8.count <= 2048 && !string.contains("\u{0}")
}

public struct RecordID: Hashable, Codable, Sendable {
    public let recordName: String
    public let zoneName: String
    public let zoneOwnerName: String

    public init(recordName: String, zoneName: String, zoneOwnerName: String) {
        self.recordName = recordName; self.zoneName = zoneName; self.zoneOwnerName = zoneOwnerName
    }

    public init(_ id: CKRecord.ID) {
        self.init(recordName: id.recordName, zoneName: id.zoneID.zoneName, zoneOwnerName: id.zoneID.ownerName)
    }

    public var cloudKitID: CKRecord.ID {
        CKRecord.ID(recordName: recordName, zoneID: .init(zoneName: zoneName, ownerName: zoneOwnerName))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        sameBytes(lhs.recordName, rhs.recordName) && sameBytes(lhs.zoneName, rhs.zoneName) &&
        sameBytes(lhs.zoneOwnerName, rhs.zoneOwnerName)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Data(recordName.utf8)); hasher.combine(Data(zoneName.utf8)); hasher.combine(Data(zoneOwnerName.utf8))
    }

    func validate(in scope: CacheScope) throws {
        guard validIdentifier(recordName), sameBytes(zoneName, scope.zoneName),
              sameBytes(zoneOwnerName, scope.zoneOwnerName) else { throw CacheError.invalidIdentifier }
    }
}

/// Deliberately limited, lossless field subset. Missing dictionary key is
/// absent; an explicit .integer(0) is a value, not absence.
public enum RecordValue: Codable, Equatable, Sendable {
    case string(String), integer(Int64), double(Double), boolean(Bool), date(Date), data(Data)

    func validate() throws {
        switch self {
        case let .double(value): guard value.isFinite else { throw CacheError.invalidRecord }
        case let .date(value): guard value.timeIntervalSinceReferenceDate.isFinite else { throw CacheError.invalidRecord }
        default: break
        }
    }
}

/// The caller must explicitly attest a full read (no desiredKeys projection).
/// A CKRecord instance alone does not prove that every field was fetched.
public enum RecordCompleteness: Equatable, Sendable {
    case complete
    case partial
    case unknown
}

public struct RecordSnapshot: Codable, Equatable, Sendable {
    public let id: RecordID
    public let recordType: String
    public let changeTag: String?
    /// Secure-coded native CKRecord system metadata, optional for read-only backends.
    public let systemFields: Data?
    public let creationDate: Date?
    public let modificationDate: Date?
    public let fields: [String: RecordValue]

    public init(id: RecordID, recordType: String, changeTag: String? = nil,
                systemFields: Data? = nil, creationDate: Date? = nil, modificationDate: Date? = nil, fields: [String: RecordValue]) {
        self.id = id; self.recordType = recordType; self.changeTag = changeTag; self.systemFields = systemFields
        self.creationDate = creationDate; self.modificationDate = modificationDate; self.fields = fields
    }

    /// Converts only an explicitly complete record and rejects the entire record
    /// for unsupported values (assets, locations, references, arrays, etc.).
    public init(cloudKitRecord record: CKRecord, completeness: RecordCompleteness) throws {
        guard completeness == .complete else { throw CacheError.incompleteRecord }
        var fields: [String: RecordValue] = [:]
        for key in record.allKeys() {
            guard fields[key] == nil else { throw CacheError.invalidRecord }
            guard let value = record[key] else { throw CacheError.incompleteRecord }
            if let value = value as? String { fields[key] = .string(value) }
            else if let value = value as? Date { fields[key] = .date(value) }
            else if let value = value as? Data { fields[key] = .data(value) }
            else if let value = value as? NSNumber {
                if CFGetTypeID(value) == CFBooleanGetTypeID() { fields[key] = .boolean(value.boolValue) }
                else {
                    switch String(cString: value.objCType) {
                    case "c", "s", "i", "l", "q": fields[key] = .integer(value.int64Value)
                    case "C", "S", "I", "L", "Q":
                        guard value.uint64Value <= UInt64(Int64.max) else { throw CacheError.unsupportedField(key) }
                        fields[key] = .integer(value.int64Value)
                    case "f", "d":
                        guard value.doubleValue.isFinite else { throw CacheError.unsupportedField(key) }
                        fields[key] = .double(value.doubleValue)
                    default: throw CacheError.unsupportedField(key)
                    }
                }
            } else { throw CacheError.unsupportedField(key) }
        }
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        let systemFields = archiver.encodedData
        self.init(id: .init(record.recordID), recordType: record.recordType, changeTag: record.recordChangeTag,
                  systemFields: systemFields, creationDate: record.creationDate, modificationDate: record.modificationDate, fields: fields)
    }

    func validate(in scope: CacheScope) throws {
        try id.validate(in: scope)
        guard validIdentifier(recordType), fields.count <= 512,
              fields.keys.allSatisfy(validIdentifier),
              changeTag.map(validIdentifier) ?? true,
              systemFields.map({ !$0.isEmpty && $0.count <= 262_144 }) ?? true,
              creationDate?.timeIntervalSinceReferenceDate.isFinite ?? true,
              modificationDate?.timeIntervalSinceReferenceDate.isFinite ?? true else { throw CacheError.invalidRecord }
        for value in fields.values { try value.validate() }
    }
}

public struct ConfirmedRecord: Equatable, Sendable {
    public let snapshot: RecordSnapshot
    public let completeness: RecordCompleteness
    public init(snapshot: RecordSnapshot, completeness: RecordCompleteness) {
        self.snapshot = snapshot; self.completeness = completeness
    }
}

public struct CachedRecord: Equatable, Sendable {
    public let snapshot: RecordSnapshot
    public let verifiedAt: Date
}

public enum CacheLookup: Equatable, Sendable {
    case hit(CachedRecord)
    case stale(CachedRecord)
    /// No cached complete snapshot. This does not prove remote absence.
    case miss
}

public enum BackendRecord: Equatable, Sendable {
    case record(ConfirmedRecord)
    /// Must be authoritative record-not-found for the exact requested ID.
    case confirmedMissing(RecordID)
}

public enum RefreshResult: Equatable, Sendable {
    case record(CachedRecord)
    case confirmedMissing
}

/// Read-only network boundary. Implementations must attest the actual account,
/// environment and scope, not return a hardcoded claimed identity.
public protocol CloudRecordBackend: Sendable {
    func verifiedScope() async throws -> CacheScope
    func fetchRecord(id: RecordID, scope: CacheScope) async throws -> BackendRecord
}

/// Opaque in-memory lease; invalidated by an account switch, deactivation or
/// another activation. No persisted lease can bypass fresh account verification.
public struct CacheSession: Equatable, Sendable {
    public let scope: CacheScope
    let generation: UUID
}
