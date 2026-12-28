// SPDX-License-Identifier: Apache-2.0
import CloudKit
import CryptoKit
import Darwin
import Foundation
import Security

public enum ProbeFailure: String, Error, Sendable {
    case invalidConfiguration, invalidArguments, missingDevelopmentEntitlement, accountMismatch
    case accountUnavailable, zoneAlreadyExists, zoneNotProvenEmpty, unexpectedResult
    case schemaNotConfirmed, wrongAtomicOutcome, cleanupNotConfirmed, unexpectedZoneInventory
    case atomicUnexpectedSuccess, atomicMixedResult, atomicMalformedResult, atomicOtherRejection
    case groupedUnexpectedDispatch, intentionalLostAcknowledgement
}


/// CloudKit's async modify API can return genuine per-record failures rather
/// than throw. Never treat a successful call as a successful atomic write.
/// Accept only an exact rejected fixture group with an actual stale witness.
struct AtomicCASRejection {
    static func validate(saveResults: [CKRecord.ID: Result<CKRecord,Error>],
                         deleteResults: [CKRecord.ID: Result<Void,Error>],
                         stale: CKRecord.ID, other: CKRecord.ID) throws {
        guard stale != other, Set(saveResults.keys) == Set([stale,other]), deleteResults.isEmpty else {
            throw ProbeFailure.atomicMalformedResult
        }
        let successes = saveResults.values.compactMap { try? $0.get() }.count
        if successes == 2 { throw ProbeFailure.atomicUnexpectedSuccess }
        if successes != 0 { throw ProbeFailure.atomicMixedResult }
        guard case .failure(let staleError) = saveResults[stale],
              case .failure(let otherError) = saveResults[other],
              code(staleError) == .serverRecordChanged,
              code(otherError) == .batchRequestFailed else {
            throw ProbeFailure.atomicOtherRejection
        }
    }

    static func validate(thrown error: CKError, stale: CKRecord.ID, other: CKRecord.ID) throws {
        guard stale != other else { throw ProbeFailure.atomicMalformedResult }
        if error.code == .serverRecordChanged { return }
        guard error.code == .partialFailure, let details = error.partialErrorsByItemID,
              let staleError = details[AnyHashable(stale)], code(staleError) == .serverRecordChanged else {
            throw ProbeFailure.atomicOtherRejection
        }
        // A top-level partial failure may omit an aborted peer, but never
        // accept an unexpected record ID or unrelated error category.
        for (key,value) in details {
            if key == AnyHashable(stale) { continue }
            guard key == AnyHashable(other), code(value) == .batchRequestFailed else {
                throw ProbeFailure.atomicOtherRejection
            }
        }
    }
    private static func code(_ error: Error) -> CKError.Code? { (error as? CKError)?.code }
}

public enum ProbeTrialMode: String, Decodable, Sendable {
    case baseline
    /// Explicit opt-in to a different bounded sequence on the same five rows.
    case groupedWriteBack
    case conflictHandlers

    public var stageSummary: String {
        switch self {
        case .baseline: return "signature/account, fresh empty zone, seed 5 synthetic rows, writeBack restart, writeThrough, online query/projection, atomic group/delete, competing CAS, delta/restart, inventory, optional cleanup"
        case .groupedWriteBack: return "signature/account, fresh empty zone, seed 5 synthetic rows, native full batch/editable copy, overlapping local groups queue/reopen, one-group ACK then successor, real stale atomic CAS/local discard, real commit-then-drop-ACK/reopen/ambiguity/leaf discard, inventory, optional cleanup"
        case .conflictHandlers: return "signature/account, fresh empty zone, five synthetic rows, relative merge and durable restart, explicit unknown creation, dependencies, true native stale CAS, committed lost ACK, server choice and remote deletion, exact inventory/cleanup"
        }
    }
}

public enum ProbeQueryMode: String, Decodable, Sendable {
    /// Existing integer field must be queryable AND sortable.
    case integerRangeSorted
    /// Existing text field must be queryable. Optional Date sort must also
    /// use an independently confirmed existing sortable Date field.
    case textNonempty
}

public struct ProbeConfiguration: Decodable, Sendable {
    public let containerIdentifier: String
    public let zoneName: String
    public let accountSHA256: String?
    /// Must repeat the literal zone that the operator explicitly approved.
    public let approvedZoneName: String?
    public let recordType: String
    public let numberField: String
    public let textField: String
    public let queryMode: ProbeQueryMode?
    public let sortDateField: String?
    // Old, explicitly approved baseline configs retain their original scope;
    // grouped writes require the explicit new mode and a separately approved zone.
    public let trialMode: ProbeTrialMode?
    public var effectiveTrialMode: ProbeTrialMode { trialMode ?? .baseline }
    /// CloudKit SDK cannot prove a Development schema/index already exists.
    /// This assertion must come from a reviewed existing schema, not a guess.
    public let existingDevelopmentSchemaConfirmed: Bool
    public let cleanupOnSuccess: Bool

    public func validate(requireExecution: Bool) throws {
        let prefix = "CloudKitCacheProbe-"
        guard containerIdentifier.hasPrefix("iCloud."), containerIdentifier.count <= 255,
              containerIdentifier.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
                                                 ($0 >= 97 && $0 <= 122) || $0 == 46 || $0 == 45 }),
              zoneName.hasPrefix(prefix), let uuid = UUID(uuidString: String(zoneName.dropFirst(prefix.count))),
              zoneName == prefix + uuid.uuidString,
              validSchemaName(recordType), validSchemaName(numberField), validSchemaName(textField),
              numberField != textField, numberField.lowercased() != textField.lowercased()
        else { throw ProbeFailure.invalidConfiguration }
        if let dateField = sortDateField {
            guard queryMode == .textNonempty, validSchemaName(dateField),
                  dateField.lowercased() != numberField.lowercased(),
                  dateField.lowercased() != textField.lowercased()
            else { throw ProbeFailure.invalidConfiguration }
        }
        if let hash = accountSHA256 {
            guard hash.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw ProbeFailure.invalidConfiguration }
        }
        if requireExecution {
            guard existingDevelopmentSchemaConfirmed else { throw ProbeFailure.schemaNotConfirmed }
            guard accountSHA256 != nil, approvedZoneName == zoneName, queryMode != nil else { throw ProbeFailure.invalidConfiguration }
        }
    }

    /// All fields in the bounded synthetic fixture; never invent an index or
    /// write an optional third field unless explicitly configured.
    var fixtureFieldNames: Set<String> {
        Set([numberField,textField] + (sortDateField.map { [$0] } ?? []))
    }

    func queryForFixture() throws -> CKQuery {
        guard let queryMode else { throw ProbeFailure.invalidConfiguration }
        try validate(requireExecution:false)
        let query: CKQuery
        switch queryMode {
        case .integerRangeSorted:
            query = CKQuery(recordType:recordType,predicate:NSPredicate(format:"%K >= %@",numberField,NSNumber(value:0)))
            query.sortDescriptors = [NSSortDescriptor(key:numberField,ascending:true)]
        case .textNonempty:
            query = CKQuery(recordType:recordType,predicate:NSPredicate(format:"%K != %@",textField,""))
            if let sortDateField {
                query.sortDescriptors = [NSSortDescriptor(key:sortDateField,ascending:true)]
            }
        }
        return query
    }

    /// Stable synthetic timestamps, independent of numeric edits. No Date
    /// is generated or saved when the optional sort field is absent.
    func fixtureDate(recordName: String) -> Date? {
        guard sortDateField != nil,
              let index = ["a","b","c","d","e"].map({ "synthetic-"+$0 }).firstIndex(of:recordName) else { return nil }
        return Date(timeIntervalSince1970:1_700_000_000 + TimeInterval(index*60))
    }

    /// Local SDK record construction only. Every fixture row uses just the
    /// configured existing fields, and the exact one approved private zone.
    func seedRecord(label: String, zone: CKRecordZone.ID) throws -> CKRecord {
        try validate(requireExecution:false)
        guard zone.zoneName == zoneName, zone.ownerName == CKCurrentUserDefaultName,
              let index = ["a","b","c","d","e"].firstIndex(of:label) else {
            throw ProbeFailure.invalidConfiguration
        }
        let id = CKRecord.ID(recordName:"synthetic-"+label,zoneID:zone)
        let record = CKRecord(recordType:recordType,recordID:id)
        record[numberField] = NSNumber(value:Int64(index+1))
        record[textField] = id.recordName as NSString
        if let sortDateField {
            guard let date = fixtureDate(recordName:id.recordName) else { throw ProbeFailure.invalidConfiguration }
            record[sortDateField] = date as NSDate
        }
        return record
    }

    /// Numeric values at query time, after the write-back and write-through
    /// stages, are 11,22,3,4,5. Optional date values are still A...E sorted.
    var expectedQueryOrder: [String]? {
        switch queryMode {
        case .integerRangeSorted: return ["c","d","e","a","b"].map { "synthetic-"+$0 }
        case .textNonempty: return sortDateField == nil ? nil : ["a","b","c","d","e"].map { "synthetic-"+$0 }
        case nil: return nil
        }
    }

    private func validSchemaName(_ name: String) -> Bool {
        guard let first = name.utf8.first, (65...90).contains(first) || (97...122).contains(first),
              name.utf8.count <= 64,
              name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                                     (48...57).contains($0) || $0 == 95 }) else { return false }
        return !["users","recordname","recordtype","creationdate","modificationdate","recordchangetag",
                  "creatoruserrecordid","lastmodifieduserrecordid","parent","share"].contains(name.lowercased())
    }

    /// Read an owner-only regular config file without following symlinks.
    public static func load(from path: String) throws -> ProbeConfiguration {
        let fd = open(path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw ProbeFailure.invalidConfiguration }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
              (1...16384).contains(info.st_size) else { throw ProbeFailure.invalidConfiguration }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try file.read(upToCount: 16385) ?? Data()
        guard bytes.count == info.st_size else { throw ProbeFailure.invalidConfiguration }
        return try JSONDecoder().decode(Self.self,from:bytes)
    }
}

public struct SignedCloudKitScope: Sendable {
    public let environment: String?
    public let containers: [String]
    public let services: [String]
    public init(environment: String?, containers: [String], services: [String]) {
        self.environment = environment; self.containers = containers; self.services = services
    }
    public func requireDevelopment(container: String) throws {
        guard environment == "Development", containers.contains(container), services.contains("CloudKit")
        else { throw ProbeFailure.missingDevelopmentEntitlement }
    }
    /// Read the *actual process signature*, not a supplied .entitlements file.
    public static func current() throws -> SignedCloudKitScope {
        guard let task = SecTaskCreateFromSelf(nil) else { throw ProbeFailure.missingDevelopmentEntitlement }
        func value(_ key: String) -> Any? { SecTaskCopyValueForEntitlement(task,key as CFString,nil) }
        return .init(environment:value("com.apple.developer.icloud-container-environment") as? String,
            containers:value("com.apple.developer.icloud-container-identifiers") as? [String] ?? [],
            services:value("com.apple.developer.icloud-services") as? [String] ?? [])
    }
}

public enum ProbeMode: String, Sendable { case plan = "--plan", accountDigest = "--account-digest", execute = "--execute" }

public struct ProbeCommand: Sendable {
    public let mode: ProbeMode
    public let configurationPath: String
    public init(arguments: [String]) throws {
        guard arguments.count == 3, let mode = ProbeMode(rawValue: arguments[0]),
              arguments[1] == "--config", !arguments[2].isEmpty else { throw ProbeFailure.invalidArguments }
        self.mode = mode; configurationPath = arguments[2]
    }
}

func digest(_ value: String) -> String {
    SHA256.hash(data:Data(value.utf8)).map { String(format:"%02x",$0) }.joined()
}

/// Attestation-only path reads just the exact signed Development account,
/// never lists record zones, subscriptions, schemas or record data.
public func accountDigest(configuration: ProbeConfiguration) async throws -> String {
    try configuration.validate(requireExecution:false)
    try SignedCloudKitScope.current().requireDevelopment(container:configuration.containerIdentifier)
    let container = CKContainer(identifier:configuration.containerIdentifier)
    guard try await container.accountStatus() == .available else { throw ProbeFailure.accountUnavailable }
    let account = try await container.userRecordID()
    try SignedCloudKitScope.current().requireDevelopment(container:configuration.containerIdentifier)
    guard try await container.accountStatus() == .available else { throw ProbeFailure.accountUnavailable }
    return digest(account.recordName)
}

public func printRedactedFailure(_ error: Error, stage: String) {
    if let failure = error as? ProbeFailure { print("FAIL stage=\(stage) safety=\(failure.rawValue)") }
    else if let cloud = error as? CKError { print("FAIL stage=\(stage) cloudKitCode=\(cloud.code.rawValue)") }
    else { print("FAIL stage=\(stage) category=other") }
}
