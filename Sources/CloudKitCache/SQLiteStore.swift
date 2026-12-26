// SPDX-License-Identifier: Apache-2.0
import CSQLite
import Darwin
import Foundation

/// Cache files are app-owned and disposable, but never automatically deleted.
final class SQLiteStore {
    static let applicationID: Int64 = 0x434B4348 // CKCH
    static let maximumPayload = 1_048_576
    static let maximumBatchBytes = 8_388_608
    private var db: OpaquePointer!
    private var ownerFD: Int32 = -1
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    init(url: URL, exclusiveOwner: Bool = false) throws {
        let (path, created) = try Self.preparePath(url)
        // Separate inert lock file: Darwin flock on the database itself
        // conflicts with SQLite's own file locking. Never unlink the lock
        // while another owner may exist.
        let fd = open(path + ".owner-lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw CacheError.insecureFile }
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size == 0 else {
            close(fd); throw CacheError.insecureFile
        }
        guard flock(fd, (exclusiveOwner ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            close(fd); throw CacheError.storeInUse
        }
        ownerFD = fd
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        let rc = sqlite3_open_v2(path, &opened, flags, nil)
        guard rc == SQLITE_OK, let opened else {
            if let opened { sqlite3_close(opened) }
            close(fd); ownerFD = -1
            throw CacheError.databaseFailure(rc)
        }
        db = opened
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        do {
            try execute("PRAGMA trusted_schema=OFF")
            try execute("PRAGMA busy_timeout=3000")
            if created {
                try transaction {
                    try execute("PRAGMA application_id=\(Self.applicationID)")
                    try execute("PRAGMA user_version=1")
                    try execute("""
                        CREATE TABLE records(
                          scope TEXT NOT NULL, record_name TEXT NOT NULL, record_type TEXT NOT NULL,
                          verified_at REAL NOT NULL, payload BLOB NOT NULL,
                          PRIMARY KEY(scope, record_name)
                        ) WITHOUT ROWID
                        """)
                    try execute("CREATE INDEX records_by_type ON records(scope,record_type,record_name)")
                }
            }
            let version = try scalar("PRAGMA user_version")
            guard try scalar("PRAGMA application_id") == Self.applicationID,
                  (1...3).contains(version) else { throw CacheError.incompatibleStore }
            let check = try statement("PRAGMA quick_check(1)")
            defer { sqlite3_finalize(check) }
            guard sqlite3_step(check) == SQLITE_ROW, text(check, 0) == "ok",
                  sqlite3_step(check) == SQLITE_DONE else { throw CacheError.corruptedStore }
            // Avoid persistent WAL/SHM sidecars. Existing hot rollback journals
            // are recovered only by SQLite after owner/regular-file validation.
            try execute("PRAGMA journal_mode=DELETE")
            try execute("PRAGMA synchronous=FULL")
            if version == 1 { try migrateToZoneCache() }
            if version <= 2 { try migrateToOutbox() }
        } catch {
            sqlite3_close(opened)
            db = nil
            close(fd); ownerFD = -1
            throw error
        }
    }

    deinit { if let db { sqlite3_close(db) }; if ownerFD >= 0 { close(ownerFD) } }

    private static func preparePath(_ url: URL) throws -> (String, Bool) {
        guard url.isFileURL, !url.lastPathComponent.isEmpty,
              url.lastPathComponent != ".", url.lastPathComponent != ".." else { throw CacheError.insecureFile }
        let parent = url.deletingLastPathComponent().standardizedFileURL
        // The caller must create a dedicated owner-only directory. Resolve
        // system symlinks in ancestors (such as /var) but reject a symlink
        // directory itself and a symlink final component.
        var directory = stat()
        guard lstat(parent.path, &directory) == 0,
              directory.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              directory.st_uid == geteuid(), directory.st_mode & 0o077 == 0 else { throw CacheError.insecureFile }
        guard let resolved = realpath(parent.path, nil) else { throw CacheError.insecureFile }
        defer { free(resolved) }
        // Foundation URLs can preserve system /var aliases on macOS. Use the
        // actual canonical POSIX path so SQLite's NOFOLLOW remains enabled.
        let path = String(cString: resolved) + "/" + url.lastPathComponent
        func validateFile(_ name: String, mustExist: Bool) throws -> Bool {
            var info = stat()
            if lstat(name, &info) != 0 {
                if errno == ENOENT && !mustExist { return false }
                throw CacheError.insecureFile
            }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & 0o077 == 0 else { throw CacheError.insecureFile }
            return true
        }
        let existed = try validateFile(path, mustExist: false)
        let journal = try validateFile(path + "-journal", mustExist: false)
        // WAL files are not part of this format; don't open or delete them.
        guard try !validateFile(path + "-wal", mustExist: false),
              try !validateFile(path + "-shm", mustExist: false),
              existed || !journal else { throw CacheError.insecureFile }
        if existed {
            // Check ownership and format before SQLite can recover a hot
            // journal or modify any page of an unrelated database.
            let fd = open(path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { throw CacheError.insecureFile }
            defer { close(fd) }
            var header = [UInt8](repeating: 0, count: 100)
            let count = header.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 100, 0) }
            guard count == 100, Array(header.prefix(16)) == Array("SQLite format 3\0".utf8) else { throw CacheError.corruptedStore }
            let application = header[68..<72].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
            let version = header[60..<64].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
            guard application == Self.applicationID, (1...3).contains(version), header[18] == 1, header[19] == 1 else { throw CacheError.incompatibleStore }
        } else {
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { throw CacheError.insecureFile }
            guard close(fd) == 0 else { throw CacheError.insecureFile }
        }
        return (path, !existed)
    }

    private func execute(_ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw failure(rc) }
    }

    private func scalar(_ sql: String) throws -> Int64 {
        let s = try statement(sql)
        defer { sqlite3_finalize(s) }
        try require(sqlite3_step(s), SQLITE_ROW)
        return sqlite3_column_int64(s, 0)
    }

    private func statement(_ sql: String) throws -> OpaquePointer {
        var result: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &result, nil)
        guard rc == SQLITE_OK, let result else { throw failure(rc) }
        return result
    }

    private func failure(_ rc: Int32) -> CacheError {
        switch rc & 0xff {
        case SQLITE_CORRUPT, SQLITE_NOTADB: return .corruptedStore
        default: return .databaseFailure(rc)
        }
    }

    private func require(_ actual: Int32, _ expected: Int32 = SQLITE_OK) throws {
        guard actual == expected else { throw failure(actual) }
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func bind(_ value: String, to index: Int32, _ s: OpaquePointer) throws {
        try require(sqlite3_bind_text(s, index, value, -1, transient))
    }

    private func text(_ s: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(s, column) == SQLITE_TEXT, let ptr = sqlite3_column_text(s, column) else { return nil }
        let n = Int(sqlite3_column_bytes(s, column))
        return String(bytes: UnsafeBufferPointer(start: ptr, count: n), encoding: .utf8)
    }

    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try work(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }

    private func decode(_ s: OpaquePointer, scope: CacheScope) throws -> CachedRecord {
        guard let name = text(s, 0), let type = text(s, 1),
              sqlite3_column_type(s, 2) == SQLITE_FLOAT || sqlite3_column_type(s, 2) == SQLITE_INTEGER,
              sqlite3_column_type(s, 3) == SQLITE_BLOB else { throw CacheError.corruptedStore }
        let time = sqlite3_column_double(s, 2)
        let n = Int(sqlite3_column_bytes(s, 3))
        guard time.isFinite, n > 0, n <= Self.maximumPayload, let ptr = sqlite3_column_blob(s, 3) else { throw CacheError.corruptedStore }
        let snapshot: RecordSnapshot
        do {
            snapshot = try decoder.decode(RecordSnapshot.self, from: Data(bytes: ptr, count: n))
            try snapshot.validate(in: scope)
        } catch { throw CacheError.corruptedStore }
        guard sameBytes(snapshot.id.recordName, name), sameBytes(snapshot.recordType, type) else { throw CacheError.corruptedStore }
        return .init(snapshot: snapshot, verifiedAt: Date(timeIntervalSince1970: time))
    }

    func record(scope: CacheScope, id: RecordID) throws -> CachedRecord? {
        let s = try statement("SELECT record_name,record_type,verified_at,payload FROM records WHERE scope=? AND record_name=?")
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try bind(id.recordName, to: 2, s)
        let result = sqlite3_step(s)
        if result == SQLITE_DONE { return nil }
        try require(result, SQLITE_ROW)
        let record = try decode(s, scope: scope)
        try require(sqlite3_step(s), SQLITE_DONE)
        return record
    }

    func records(scope: CacheScope, recordType: String, after: String?, limit: Int) throws -> [CachedRecord] {
        let s = try statement("""
            SELECT record_name,record_type,verified_at,payload FROM records
            WHERE scope=? AND record_type=? AND record_name>? ORDER BY record_name LIMIT ?
            """)
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try bind(recordType, to: 2, s)
        try bind(after ?? "", to: 3, s)
        try require(sqlite3_bind_int(s, 4, Int32(limit)))
        var result: [CachedRecord] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { return result }
            try require(rc, SQLITE_ROW)
            result.append(try decode(s, scope: scope))
        }
    }

    private enum RowTable: String { case records, staging = "zone_staging" }

    private func migrateToZoneCache() throws {
        try transaction {
            // Another process may already have migrated the file while this
            // connection was waiting for its write lock.
            let version = try scalar("PRAGMA user_version")
            if version == 2 || version == 3 { return }
            guard version == 1 else { throw CacheError.incompatibleStore }
            try execute("""
                CREATE TABLE zone_sync(
                  scope TEXT PRIMARY KEY, format TEXT NOT NULL, token BLOB,
                  mode INTEGER NOT NULL, dirty INTEGER NOT NULL, unavailable INTEGER NOT NULL,
                  last_complete REAL, version TEXT NOT NULL
                ) WITHOUT ROWID
                """)
            try execute("""
                CREATE TABLE zone_staging(
                  scope TEXT NOT NULL, record_name TEXT NOT NULL, record_type TEXT NOT NULL,
                  verified_at REAL NOT NULL, payload BLOB NOT NULL,
                  PRIMARY KEY(scope, record_name)
                ) WITHOUT ROWID
                """)
            try execute("PRAGMA user_version=2")
        }
    }

    private func applyRows(table: RowTable, scope: CacheScope, saved: [RecordSnapshot],
                           deleted: [RecordID], verifiedAt: Date) throws {
        let tableName = table.rawValue
        let save = try statement("""
            INSERT INTO \(tableName)(scope,record_name,record_type,verified_at,payload) VALUES(?,?,?,?,?)
            ON CONFLICT(scope,record_name) DO UPDATE SET
              record_type=excluded.record_type,verified_at=excluded.verified_at,payload=excluded.payload
            """)
        defer { sqlite3_finalize(save) }
        let remove = try statement("DELETE FROM \(tableName) WHERE scope=? AND record_name=?")
        defer { sqlite3_finalize(remove) }
        var batchBytes = 0
        for record in saved {
            let payload = try encoder.encode(record)
            guard payload.count <= Self.maximumPayload, payload.count <= Self.maximumBatchBytes - batchBytes else { throw CacheError.limitExceeded }
            batchBytes += payload.count
            try bind(scope.storageKey, to: 1, save)
            try bind(record.id.recordName, to: 2, save)
            try bind(record.recordType, to: 3, save)
            try require(sqlite3_bind_double(save, 4, verifiedAt.timeIntervalSince1970))
            try require(payload.withUnsafeBytes { sqlite3_bind_blob(save, 5, $0.baseAddress, Int32(payload.count), transient) })
            try require(sqlite3_step(save), SQLITE_DONE)
            try require(sqlite3_reset(save)); try require(sqlite3_clear_bindings(save))
        }
        for id in deleted {
            try bind(scope.storageKey, to: 1, remove); try bind(id.recordName, to: 2, remove)
            try require(sqlite3_step(remove), SQLITE_DONE)
            try require(sqlite3_reset(remove)); try require(sqlite3_clear_bindings(remove))
        }
    }

    private func clearRows(table: RowTable, scope: CacheScope) throws {
        let s = try statement("DELETE FROM \(table.rawValue) WHERE scope=?")
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try require(sqlite3_step(s), SQLITE_DONE)
    }

    func apply(scope: CacheScope, saved: [RecordSnapshot], deleted: [RecordID], verifiedAt: Date) throws {
        try transaction {
            try applyRows(table: .records, scope: scope, saved: saved, deleted: deleted, verifiedAt: verifiedAt)
            if !saved.isEmpty || !deleted.isEmpty { try resetCheckpointAfterDirectChange(scope: scope) }
        }
    }

    private func resetCheckpointAfterDirectChange(scope: CacheScope) throws {
        if let state = try checkpoint(scope: scope) {
            // A direct authoritative result may be newer than the last zone
            // token. Do not replay a stale delta over that record.
            try clearRows(table: .staging, scope: scope)
            try writeCheckpoint(scope: scope, .init(format: state.format, token: nil, mode: .rebuilding,
                dirty: true, unavailable: false, lastComplete: state.lastComplete, version: UUID()))
        }
    }

    func checkpoint(scope: CacheScope) throws -> ZoneCheckpoint? {
        let s = try statement("SELECT format,token,mode,dirty,unavailable,last_complete,version FROM zone_sync WHERE scope=?")
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s)
        let rc = sqlite3_step(s)
        if rc == SQLITE_DONE { return nil }
        try require(rc, SQLITE_ROW)
        guard let format = text(s, 0), validIdentifier(format),
              sqlite3_column_type(s, 2) == SQLITE_INTEGER,
              let mode = ZoneCheckpoint.Mode(rawValue: sqlite3_column_int64(s, 2)),
              sqlite3_column_type(s, 3) == SQLITE_INTEGER, sqlite3_column_type(s, 4) == SQLITE_INTEGER,
              let rawVersion = text(s, 6), let version = UUID(uuidString: rawVersion) else { throw CacheError.corruptedStore }
        let dirtyInt = sqlite3_column_int64(s, 3), unavailableInt = sqlite3_column_int64(s, 4)
        guard (0...1).contains(dirtyInt), (0...1).contains(unavailableInt) else { throw CacheError.corruptedStore }
        let token: ZoneChangeToken?
        if sqlite3_column_type(s, 1) == SQLITE_NULL { token = nil }
        else {
            let length = Int(sqlite3_column_bytes(s, 1))
            guard sqlite3_column_type(s, 1) == SQLITE_BLOB, length > 0, length <= ZoneChangeToken.maximumBytes,
                  let pointer = sqlite3_column_blob(s, 1) else { throw CacheError.corruptedStore }
            token = try ZoneChangeToken(data: Data(bytes: pointer, count: length))
        }
        let lastComplete: Date?
        if sqlite3_column_type(s, 5) == SQLITE_NULL { lastComplete = nil }
        else {
            guard sqlite3_column_type(s, 5) == SQLITE_FLOAT || sqlite3_column_type(s, 5) == SQLITE_INTEGER else { throw CacheError.corruptedStore }
            let time = sqlite3_column_double(s, 5)
            guard time.isFinite else { throw CacheError.corruptedStore }
            lastComplete = Date(timeIntervalSince1970: time)
        }
        guard mode == .rebuilding || token != nil && lastComplete != nil,
              mode != .rebuilding || dirtyInt == 1,
              unavailableInt == 0 || mode == .rebuilding && dirtyInt == 1 && token == nil
        else { throw CacheError.corruptedStore }
        try require(sqlite3_step(s), SQLITE_DONE)
        return .init(format: format, token: token, mode: mode, dirty: dirtyInt == 1,
                     unavailable: unavailableInt == 1, lastComplete: lastComplete, version: version)
    }

    private func writeCheckpoint(scope: CacheScope, _ value: ZoneCheckpoint) throws {
        let s = try statement("""
            INSERT INTO zone_sync(scope,format,token,mode,dirty,unavailable,last_complete,version) VALUES(?,?,?,?,?,?,?,?)
            ON CONFLICT(scope) DO UPDATE SET format=excluded.format,token=excluded.token,mode=excluded.mode,
              dirty=excluded.dirty,unavailable=excluded.unavailable,last_complete=excluded.last_complete,version=excluded.version
            """)
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try bind(value.format, to: 2, s)
        if let token = value.token {
            try require(token.data.withUnsafeBytes { sqlite3_bind_blob(s, 3, $0.baseAddress, Int32(token.data.count), transient) })
        } else { try require(sqlite3_bind_null(s, 3)) }
        try require(sqlite3_bind_int64(s, 4, value.mode.rawValue))
        try require(sqlite3_bind_int(s, 5, value.dirty ? 1 : 0))
        try require(sqlite3_bind_int(s, 6, value.unavailable ? 1 : 0))
        if let date = value.lastComplete { try require(sqlite3_bind_double(s, 7, date.timeIntervalSince1970)) }
        else { try require(sqlite3_bind_null(s, 7)) }
        try bind(value.version.uuidString, to: 8, s); try require(sqlite3_step(s), SQLITE_DONE)
    }

    func beginZoneRefresh(scope: CacheScope, format: String) throws -> ZoneCheckpoint {
        var next: ZoneCheckpoint?
        try transaction {
            let existing = try checkpoint(scope: scope)
            if let existing, !sameBytes(existing.format, format) { throw CacheError.tokenFormatMismatch }
            if existing == nil { try clearRows(table: .staging, scope: scope) }
            let value = ZoneCheckpoint(format: format, token: existing?.token, mode: existing?.mode ?? .rebuilding,
                dirty: true, unavailable: false, lastComplete: existing?.lastComplete, version: UUID())
            try writeCheckpoint(scope: scope, value)
            next = value
        }
        guard let next else { throw CacheError.corruptedStore }
        return next
    }

    /// A fresh traversal discards only private staging and the old checkpoint,
    /// not published records. It is safe even when the previous token expired.
    func restartZone(scope: CacheScope, format: String, expected: ZoneCheckpoint?, unavailable: Bool) throws {
        try transaction {
            let existing = try checkpoint(scope: scope)
            if let expected, existing != expected { throw CacheError.checkpointChanged }
            try clearRows(table: .staging, scope: scope)
            try writeCheckpoint(scope: scope, .init(format: format, token: nil, mode: .rebuilding,
                dirty: true, unavailable: unavailable, lastComplete: existing?.lastComplete, version: UUID()))
        }
    }

    func commitZonePage(scope: CacheScope, expected: ZoneCheckpoint, page: ZoneChangePage, now: Date) throws -> ZoneCheckpoint {
        var next: ZoneCheckpoint?
        try transaction {
            guard try checkpoint(scope: scope) == expected else { throw CacheError.checkpointChanged }
            let table: RowTable = expected.mode == .rebuilding ? .staging : .records
            try applyRows(table: table, scope: scope, saved: page.modified.map(\.snapshot),
                          deleted: page.deleted, verifiedAt: now)
            if !page.moreComing {
                if expected.mode == .rebuilding {
                    // Only a fully successful traversal can replace the old
                    // snapshot, including rows absent from the new inventory.
                    try clearRows(table: .records, scope: scope)
                    let copy = try statement("""
                        INSERT INTO records(scope,record_name,record_type,verified_at,payload)
                        SELECT scope,record_name,record_type,?,payload FROM zone_staging WHERE scope=?
                        """)
                    defer { sqlite3_finalize(copy) }
                    try require(sqlite3_bind_double(copy, 1, now.timeIntervalSince1970))
                    try bind(scope.storageKey, to: 2, copy); try require(sqlite3_step(copy), SQLITE_DONE)
                    try clearRows(table: .staging, scope: scope)
                }
                // For incremental completion, last_complete below verifies
                // unchanged rows without rewriting the entire inventory.
            }
            let value = ZoneCheckpoint(format: expected.format, token: page.nextToken,
                mode: page.moreComing ? expected.mode : .incremental, dirty: page.moreComing,
                unavailable: false, lastComplete: page.moreComing ? expected.lastComplete : now, version: UUID())
            try writeCheckpoint(scope: scope, value)
            next = value
        }
        guard let next else { throw CacheError.corruptedStore }
        return next
    }

    private static let maximumOutboxRecordBytes = 4_194_304
    private static let maximumOutboxScopeBytes = 67_108_864

    /// The outbox stores user data, unlike the disposable replica and staging.
    /// Its normalized head/tail payload is itself the immediate projection.
    private func migrateToOutbox() throws {
        try transaction {
            let version = try scalar("PRAGMA user_version")
            if version == 3 { return }
            guard version == 2 else { throw CacheError.incompatibleStore }
            try execute("""
                CREATE TABLE pending_writes(
                  scope TEXT NOT NULL, record_name TEXT NOT NULL, record_type TEXT NOT NULL,
                  head_state INTEGER NOT NULL, payload BLOB NOT NULL,
                  PRIMARY KEY(scope, record_name)
                ) WITHOUT ROWID
                """)
            try execute("CREATE INDEX pending_by_type ON pending_writes(scope,record_type,record_name)")
            try execute("CREATE INDEX pending_by_state ON pending_writes(scope,head_state,record_name)")
            try execute("PRAGMA user_version=3")
        }
    }

    private func decodeOutbox(_ s: OpaquePointer, scope: CacheScope) throws -> OutboxEntry {
        guard let name = text(s, 0), let type = text(s, 1),
              sqlite3_column_type(s, 2) == SQLITE_INTEGER, sqlite3_column_type(s, 3) == SQLITE_BLOB else {
            throw CacheError.corruptedStore
        }
        let code = sqlite3_column_int(s, 2)
        let count = Int(sqlite3_column_bytes(s, 3))
        guard count > 0, count <= Self.maximumOutboxRecordBytes,
              let bytes = sqlite3_column_blob(s, 3) else { throw CacheError.corruptedStore }
        do {
            let entry = try decoder.decode(OutboxEntry.self, from: Data(bytes: bytes, count: count))
            try entry.validate(in: scope)
            guard sameBytes(entry.latest.draft.id.recordName, name), sameBytes(entry.latest.draft.recordType, type),
                  entry.stateCode == code else { throw CacheError.corruptedStore }
            return entry
        } catch { throw CacheError.corruptedStore }
    }

    func pending(scope: CacheScope, id: RecordID) throws -> OutboxEntry? {
        let s = try statement("SELECT record_name,record_type,head_state,payload FROM pending_writes WHERE scope=? AND record_name=?")
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try bind(id.recordName, to: 2, s)
        let rc = sqlite3_step(s)
        if rc == SQLITE_DONE { return nil }
        try require(rc, SQLITE_ROW)
        let entry = try decodeOutbox(s, scope: scope)
        try require(sqlite3_step(s), SQLITE_DONE)
        return entry
    }

    func nextPending(scope: CacheScope) throws -> OutboxEntry? {
        let s = try statement("""
            SELECT record_name,record_type,head_state,payload FROM pending_writes
            WHERE scope=? AND head_state != 2 ORDER BY record_name LIMIT 1
            """)
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s)
        let rc = sqlite3_step(s)
        if rc == SQLITE_DONE { return nil }
        try require(rc, SQLITE_ROW)
        return try decodeOutbox(s, scope: scope)
    }

    func pendingCounts(scope: CacheScope) throws -> (count: Int, conflicts: Int) {
        let s = try statement("SELECT count(*),coalesce(sum(CASE WHEN head_state=2 THEN 1 ELSE 0 END),0) FROM pending_writes WHERE scope=?")
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try require(sqlite3_step(s), SQLITE_ROW)
        return (Int(sqlite3_column_int64(s, 0)), Int(sqlite3_column_int64(s, 1)))
    }

    private func writeOutbox(scope: CacheScope, entry: OutboxEntry) throws {
        try entry.validate(in: scope)
        let data = try encoder.encode(entry)
        guard data.count <= Self.maximumOutboxRecordBytes else { throw CacheError.limitExceeded }
        let id = entry.latest.draft.id
        let budget = try statement("SELECT count(*),coalesce(sum(length(payload)),0) FROM pending_writes WHERE scope=? AND record_name != ?")
        defer { sqlite3_finalize(budget) }
        try bind(scope.storageKey, to: 1, budget); try bind(id.recordName, to: 2, budget)
        try require(sqlite3_step(budget), SQLITE_ROW)
        let otherCount = sqlite3_column_int64(budget, 0), otherBytes = sqlite3_column_int64(budget, 1)
        guard otherCount < Int64(CloudKitCache.maximumPendingRecords),
              otherBytes <= Int64(Self.maximumOutboxScopeBytes - data.count) else { throw CacheError.limitExceeded }
        let s = try statement("""
            INSERT INTO pending_writes(scope,record_name,record_type,head_state,payload) VALUES(?,?,?,?,?)
            ON CONFLICT(scope,record_name) DO UPDATE SET record_type=excluded.record_type,
            head_state=excluded.head_state,payload=excluded.payload
            """)
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try bind(id.recordName, to: 2, s)
        try bind(entry.latest.draft.recordType, to: 3, s)
        try require(sqlite3_bind_int(s, 4, entry.stateCode))
        try require(data.withUnsafeBytes { sqlite3_bind_blob(s, 5, $0.baseAddress, Int32(data.count), transient) })
        try require(sqlite3_step(s), SQLITE_DONE)
    }

    private func removeOutbox(scope: CacheScope, id: RecordID) throws {
        let s = try statement("DELETE FROM pending_writes WHERE scope=? AND record_name=?")
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try bind(id.recordName, to: 2, s)
        try require(sqlite3_step(s), SQLITE_DONE)
    }

    func checkExpectation(scope: CacheScope, id: RecordID, expectation: LocalSaveExpectation, absent: Bool) throws {
        let entry = try pending(scope: scope, id: id)
        switch expectation {
        case .pending(let revision):
            guard entry?.latest.revision == revision else { throw CacheError.staleLocalRevision }
        case .confirmed(let tag):
            guard entry == nil, let current = try record(scope: scope, id: id)?.snapshot.changeTag,
                  sameBytes(current, tag) else { throw CacheError.staleLocalRevision }
        case .absent:
            guard entry == nil, try record(scope: scope, id: id) == nil, absent else { throw CacheError.unverifiedWriteBase }
        }
    }

    func enqueue(scope: CacheScope, draft: RecordDraft, confirmedAbsent: Bool, expectation: LocalSaveExpectation?) throws -> SaveReceipt {
        let mutation = PendingMutation(revision: UUID(), draft: draft)
        // Bound the user value itself separately from the envelope/base.
        guard try encoder.encode(draft).count <= Self.maximumPayload else { throw CacheError.limitExceeded }
        try transaction {
            if let expectation { try checkExpectation(scope: scope, id: draft.id, expectation: expectation, absent: confirmedAbsent) }
            let entry: OutboxEntry
            if var existing = try pending(scope: scope, id: draft.id) {
                guard sameBytes(existing.latest.draft.recordType, draft.recordType) else { throw CacheError.invalidRecord }
                if existing.head.state == .queued {
                    // Only a never-dispatched absolute value can be superseded.
                    existing.head = .init(mutation: mutation, base: existing.head.base, state: .queued, attempts: 0)
                    existing.tail = nil
                } else {
                    // Do not alter the head already sent (or conflicted).
                    existing.tail = mutation
                }
                entry = existing
            } else {
                let base: SaveBase
                if let current = try record(scope: scope, id: draft.id)?.snapshot {
                    guard sameBytes(current.recordType, draft.recordType), current.changeTag != nil else {
                        throw CacheError.unverifiedWriteBase
                    }
                    base = .existing(current)
                } else {
                    guard confirmedAbsent else { throw CacheError.unverifiedWriteBase }
                    base = .confirmedAbsent
                }
                entry = .init(head: .init(mutation: mutation, base: base, state: .queued, attempts: 0))
            }
            try writeOutbox(scope: scope, entry: entry)
        }
        return .init(id: draft.id, revision: mutation.revision)
    }

    /// Exact head revision is checked, not the latest tail revision; B can be
    /// committed locally while A is being fetched/sent without erasing B.
    private func exactHead(scope: CacheScope, id: RecordID, revision: UUID) throws -> OutboxEntry {
        guard let entry = try pending(scope: scope, id: id), entry.head.mutation.revision == revision,
              entry.stateCode != 2 else { throw CacheError.outboxChanged }
        return entry
    }

    func markAttempt(scope: CacheScope, id: RecordID, revision: UUID) throws -> RecordSaveRequest {
        var request: RecordSaveRequest?
        try transaction {
            var entry = try exactHead(scope: scope, id: id, revision: revision)
            guard entry.head.attempts < CloudKitCache.maximumSendAttempts else { throw CacheError.limitExceeded }
            entry.head.state = .reconciling
            entry.head.attempts += 1
            try writeOutbox(scope: scope, entry: entry)
            request = .init(revision: revision, draft: entry.head.mutation.draft, base: entry.head.base)
        }
        guard let request else { throw CacheError.corruptedStore }
        return request
    }

    func markConflict(scope: CacheScope, id: RecordID, revision: UUID, reason: WriteConflict) throws {
        try transaction {
            var entry = try exactHead(scope: scope, id: id, revision: revision)
            entry.head.state = .conflict(reason)
            try writeOutbox(scope: scope, entry: entry)
        }
    }

    func acknowledge(scope: CacheScope, id: RecordID, revision: UUID, snapshot: RecordSnapshot, now: Date) throws {
        try transaction {
            let entry = try exactHead(scope: scope, id: id, revision: revision)
            guard entry.head.mutation.draft.matches(snapshot), snapshot.changeTag != nil else { throw CacheError.invalidRecord }
            try snapshot.validate(in: scope)
            try applyRows(table: .records, scope: scope, saved: [snapshot], deleted: [], verifiedAt: now)
            try resetCheckpointAfterDirectChange(scope: scope)
            if let tail = entry.tail {
                // Rebase only the precise successor after A is confirmed.
                // The locally accepted draft and revision of B never change.
                let promoted = OutboxEntry(head: .init(mutation: tail, base: .existing(snapshot), state: .queued, attempts: 0))
                try writeOutbox(scope: scope, entry: promoted)
            } else {
                try removeOutbox(scope: scope, id: id)
            }
        }
    }

    func discardPending(scope: CacheScope, id: RecordID, expectedLatest: UUID) throws {
        try transaction {
            guard let entry = try pending(scope: scope, id: id), entry.latest.revision == expectedLatest else {
                throw CacheError.outboxChanged
            }
            // A potentially in-flight/indeterminate submission cannot be
            // discarded until reconciled. Caller must explicitly accept loss
            // of a never-sent or conflicted local projection.
            guard entry.head.state != .reconciling else { throw CacheError.pendingWork }
            try removeOutbox(scope: scope, id: id)
            // Don't expose an older replica as authoritative after discard.
            try applyRows(table: .records, scope: scope, saved: [], deleted: [id], verifiedAt: .distantPast)
            try resetCheckpointAfterDirectChange(scope: scope)
        }
    }

    func effectiveIDs(scope: CacheScope, type: String, after: String?, limit: Int) throws -> [RecordID] {
        let s = try statement("""
            SELECT r.record_name FROM records r WHERE r.scope=? AND r.record_type=? AND r.record_name>?
              AND NOT EXISTS(SELECT 1 FROM pending_writes p WHERE p.scope=r.scope AND p.record_name=r.record_name)
            UNION
            SELECT record_name FROM pending_writes WHERE scope=? AND record_type=? AND record_name>?
            ORDER BY record_name LIMIT ?
            """)
        defer { sqlite3_finalize(s) }
        for first in [Int32(1), Int32(4)] {
            try bind(scope.storageKey, to: first, s); try bind(type, to: first + 1, s)
            try bind(after ?? "", to: first + 2, s)
        }
        try require(sqlite3_bind_int(s, 7, Int32(limit)))
        var ids: [RecordID] = []
        while true {
            let result = sqlite3_step(s)
            if result == SQLITE_DONE { return ids }
            try require(result, SQLITE_ROW)
            guard let name = text(s, 0), validIdentifier(name) else { throw CacheError.corruptedStore }
            ids.append(.init(recordName: name, zoneName: scope.zoneName, zoneOwnerName: scope.zoneOwnerName))
        }
    }

    func invalidate(scope: CacheScope, requireEmptyOutbox: Bool = false) throws {
        // Pending writes are durable user data. Never erase them during a
        // disposable replica invalidation or zone reset.
        try transaction {
            if requireEmptyOutbox, try pendingCounts(scope: scope).count != 0 { throw CacheError.pendingWork }
            try clearRows(table: .records, scope: scope)
            try clearRows(table: .staging, scope: scope)
            let s = try statement("DELETE FROM zone_sync WHERE scope=?")
            defer { sqlite3_finalize(s) }
            try bind(scope.storageKey, to: 1, s); try require(sqlite3_step(s), SQLITE_DONE)
        }
    }
}
