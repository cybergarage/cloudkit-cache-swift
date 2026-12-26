// SPDX-License-Identifier: Apache-2.0
import CloudKit
import Foundation

/// The native SDK page, including its opaque continuation and per-ID errors.
/// A page is not a complete authoritative zone inventory.
public typealias NativeQueryResult = (
    matchResults: [(CKRecord.ID, Result<CKRecord, Error>)],
    queryCursor: CKQueryOperation.Cursor?
)

/// Optional native full-record batch transport. One request, no desiredKeys
/// projection. Returned CKRecord and per-ID errors retain SDK semantics.
public protocol CloudFullRecordBatchBackend: CloudRecordBackend {
    func fullRecords(for ids: [RecordID], scope: CacheScope) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
}

struct FullRecordBatchResult: Sendable {
    let results: [CKRecord.ID: Result<CKRecord, Error>]
    /// Only complete, successfully published snapshots may issue a CAS witness.
    let writable: Set<RecordID>
}

/// Optional native-shaped online read transport. Query and projection results
/// are never interpreted as complete cached records or delta checkpoints.
public protocol CloudQueryBackend: CloudRecordBackend {
    func queryRecords(matching query: CKQuery, desiredKeys: [CKRecord.FieldKey]?,
                      resultsLimit: Int, scope: CacheScope) async throws -> NativeQueryResult
    func queryRecords(continuingFrom cursor: CKQueryOperation.Cursor, desiredKeys: [CKRecord.FieldKey]?,
                      resultsLimit: Int, scope: CacheScope) async throws -> NativeQueryResult
    func projectedRecords(for ids: [RecordID], desiredKeys: [CKRecord.FieldKey],
                          scope: CacheScope) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
    func fetchRecordZone(scope: CacheScope) async throws -> CKRecordZone
}

/// Internal projection comparison is byte-exact; nil (all) is not []
/// (system fields only). No persisted cursor archives or synthetic tokens.
func sameProjection(_ lhs: [CKRecord.FieldKey]?, _ rhs: [CKRecord.FieldKey]?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): return true
    case (.some(let a), .some(let b)):
        return a.count == b.count && zip(a,b).allSatisfy { sameBytes($0.0,$0.1) }
    default: return false
    }
}

func validateProjection(_ keys: [CKRecord.FieldKey]?) throws {
    guard let keys else { return }
    guard keys.count <= 512 else { throw CacheError.limitExceeded }
    guard keys.allSatisfy(validIdentifier) else { throw CacheError.invalidIdentifier }
}

func boundedQueryLimit(_ limit: Int) throws -> Int {
    if limit == CKQueryOperation.maximumResults { return CloudKitCache.maximumBatch }
    guard (1...CloudKitCache.maximumBatch).contains(limit) else { throw CacheError.limitExceeded }
    return limit
}

/// One process-local witness tied to a particular exact native cursor object.
/// Parameterized by identity type so synthetic tests can exercise ownership
/// without inventing a CKQueryOperation.Cursor (only CloudKit can issue one).
struct QueryCursorBinding: Sendable {
    let scope: CacheScope
    let lease: UUID?
    let recordType: String
    let desiredKeys: [CKRecord.FieldKey]?
}

final class QueryCursorRegistry<Cursor: AnyObject> {
    private final class Entry {
        weak var cursor: Cursor?
        let binding: QueryCursorBinding
        init(cursor: Cursor, binding: QueryCursorBinding) {
            self.cursor = cursor; self.binding = binding
        }
    }
    private var entries: [ObjectIdentifier: Entry] = [:]
    func remember(_ cursor: Cursor, binding: QueryCursorBinding) {
        entries = entries.filter { $0.value.cursor != nil }
        if entries.count >= 64, let first = entries.keys.first {
            entries.removeValue(forKey: first)
        }
        entries[ObjectIdentifier(cursor)] = Entry(cursor: cursor, binding: binding)
    }
    func require(_ cursor: Cursor, scope: CacheScope, lease: UUID?,
                 desiredKeys: [CKRecord.FieldKey]?) throws -> QueryCursorBinding {
        guard let entry = entries[ObjectIdentifier(cursor)], entry.cursor === cursor,
              entry.binding.scope == scope, entry.binding.lease == lease,
              sameProjection(entry.binding.desiredKeys, desiredKeys) else {
            throw CacheError.invalidQueryCursor
        }
        return entry.binding
    }
    func removeAll() { entries.removeAll() }
}

/// Bind native adapter continuation even if advanced callers use the public
/// backend directly. The facade adds its own stricter per-lease witness.
actor NativeQueryCursorRegistry {
    private let registry = QueryCursorRegistry<CKQueryOperation.Cursor>()
    func remember(_ cursor: CKQueryOperation.Cursor, binding: QueryCursorBinding) {
        registry.remember(cursor, binding: binding)
    }
    func require(_ cursor: CKQueryOperation.Cursor, scope: CacheScope,
                 desiredKeys: [CKRecord.FieldKey]?) throws -> QueryCursorBinding {
        try registry.require(cursor, scope: scope, lease: nil, desiredKeys: desiredKeys)
    }
}

func validateQueryPage(_ response: NativeQueryResult, recordType: String, limit: Int,
                       scope: CacheScope) throws {
    guard response.matchResults.count <= limit else { throw CacheError.limitExceeded }
    var ids = Set<RecordID>()
    for (key, result) in response.matchResults {
        let id = RecordID(key)
        try id.validate(in: scope)
        guard ids.insert(id).inserted else { throw CacheError.duplicateIdentifier }
        if case .success(let record) = result {
            guard RecordID(record.recordID) == id, sameBytes(record.recordType, recordType) else {
                throw CacheError.invalidRecord
            }
        }
    }
}

func validateProjectedResults(_ result: [CKRecord.ID: Result<CKRecord, Error>],
                              ids: [RecordID], scope: CacheScope) throws {
    let returned = Set(result.keys.map(RecordID.init))
    guard returned == Set(ids), result.count == ids.count else { throw CacheError.invalidRecord }
    for (key, value) in result {
        let id = RecordID(key)
        try id.validate(in: scope)
        if case .success(let record) = value, RecordID(record.recordID) != id {
            throw CacheError.invalidRecord
        }
    }
}
