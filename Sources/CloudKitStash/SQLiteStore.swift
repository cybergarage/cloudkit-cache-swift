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
                  (1...4).contains(version) else { throw CacheError.incompatibleStore }
            let check = try statement("PRAGMA quick_check(1)")
            defer { sqlite3_finalize(check) }
            guard sqlite3_step(check) == SQLITE_ROW, text(check, 0) == "ok",
                  sqlite3_step(check) == SQLITE_DONE else { throw CacheError.corruptedStore }
            // Avoid persistent WAL/SHM sidecars. Existing hot rollback journals
            // are recovered only by SQLite after owner/regular-file validation.
            try execute("PRAGMA journal_mode=DELETE")
            try execute("PRAGMA synchronous=FULL")
            if version < 4 {
                // Never migrate a local format while an older owner can still
                // write its v3 rows. Downgrade to the requested shared lock only
                // after the migration is committed. A failed upgrade stops.
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CacheError.storeInUse }
                let actualVersion = try scalar("PRAGMA user_version")
                if actualVersion == 1 { try migrateToZoneCache() }
                if actualVersion <= 2 { try migrateToOutbox() }
                try migrateToGroups()
                if !exclusiveOwner {
                    guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { throw CacheError.storeInUse }
                }
            }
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
            guard application == Self.applicationID, (1...4).contains(version), header[18] == 1, header[19] == 1 else { throw CacheError.incompatibleStore }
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

    // Select the preview source in the same SQLite statement as the rows.
    // A second cache instance may publish a complete traversal concurrently;
    // never select a table using a checkpoint read from a different snapshot.
    private var previewRowsSQL: String {
        """
        WITH staged AS (
          SELECT 1 FROM zone_sync WHERE scope=?1 AND mode=0
            AND last_complete IS NULL AND unavailable=0
        )
        SELECT record_name,record_type,verified_at,payload FROM records
          WHERE scope=?1 AND NOT EXISTS(SELECT 1 FROM staged)
        UNION ALL
        SELECT record_name,record_type,verified_at,payload FROM zone_staging
          WHERE scope=?1 AND EXISTS(SELECT 1 FROM staged)
        """
    }

    func previewRecord(scope: CacheScope, id: RecordID) throws -> RecordSnapshot? {
        let s = try statement("SELECT * FROM (\(previewRowsSQL)) WHERE record_name=?2")
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try bind(id.recordName, to: 2, s)
        let result = sqlite3_step(s)
        if result == SQLITE_DONE { return nil }
        try require(result, SQLITE_ROW)
        let record = try decode(s, scope: scope).snapshot
        try require(sqlite3_step(s), SQLITE_DONE)
        return record
    }

    func previewRecords(scope: CacheScope, recordType: String, after: String?, limit: Int) throws -> [RecordSnapshot] {
        let s = try statement("""
          SELECT * FROM (\(previewRowsSQL))
          WHERE record_type=?2 AND record_name>?3 ORDER BY record_name LIMIT ?4
          """)
        defer { sqlite3_finalize(s) }
        try bind(scope.storageKey, to: 1, s); try bind(recordType, to: 2, s)
        try bind(after ?? "", to: 3, s)
        try require(sqlite3_bind_int(s, 4, Int32(limit)))
        var result: [RecordSnapshot] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { return result }
            try require(rc, SQLITE_ROW)
            result.append(try decode(s, scope: scope).snapshot)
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

    private struct StoredGroup {
        let sequence: Int64
        var group: DurableWriteGroup
    }
    // v3 supports 100 distinct records each with a possibly attempted head
    // and latest tail. Retain all of them, including at the old size limit.
    private static let maximumGroupMembersPerScope = CloudKitStash.maximumPendingRecords * 2
    private static let maximumGroupScopeBytes = maximumOutboxScopeBytes + 1_048_576

    private func migrateToGroups() throws {
        try transaction {
            let version = try scalar("PRAGMA user_version")
            if version == 4 { return }
            guard version == 3 else { throw CacheError.incompatibleStore }
            try execute("""
                CREATE TABLE pending_groups(
                  sequence INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT NOT NULL,
                  group_id TEXT NOT NULL, state INTEGER NOT NULL, payload BLOB NOT NULL,
                  UNIQUE(scope,group_id)
                )
                """)
            try execute("""
                CREATE TABLE pending_members(
                  sequence INTEGER NOT NULL, scope TEXT NOT NULL, record_name TEXT NOT NULL,
                  record_type TEXT NOT NULL, revision TEXT NOT NULL,
                  PRIMARY KEY(sequence,record_name), UNIQUE(scope,revision)
                ) WITHOUT ROWID
                """)
            try execute("CREATE INDEX pending_member_latest ON pending_members(scope,record_name,sequence)")
            try execute("CREATE INDEX pending_member_type ON pending_members(scope,record_type,record_name)")
            try execute("CREATE INDEX pending_group_scope ON pending_groups(scope,sequence)")
            // Stream legacy rows in stable scope/record order. The old scope
            // key is a hash, not a recoverable account identifier. Validate
            // structural identity using the row's own zone/owner; later reads
            // additionally validate against the actual verified session.
            let query = try statement("SELECT scope,record_name,record_type,head_state,payload FROM pending_writes ORDER BY scope,record_name")
            defer { sqlite3_finalize(query) }
            var previousScope: String?, previousZone: (String,String)?, records = 0, bytes = 0
            while true {
                let rc = sqlite3_step(query); if rc == SQLITE_DONE { break }; try require(rc, SQLITE_ROW)
                guard let scopeKey = text(query,0), scopeKey.count == 64,
                      scopeKey.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      let name = text(query,1), let type = text(query,2),
                      sqlite3_column_type(query,3) == SQLITE_INTEGER, sqlite3_column_type(query,4) == SQLITE_BLOB else { throw CacheError.corruptedStore }
                let n = Int(sqlite3_column_bytes(query,4))
                guard n > 0, n <= Self.maximumOutboxRecordBytes, let ptr = sqlite3_column_blob(query,4) else { throw CacheError.corruptedStore }
                if previousScope != scopeKey { previousScope = scopeKey; previousZone = nil; records = 0; bytes = 0 }
                records += 1; bytes += n
                guard records <= CloudKitStash.maximumPendingRecords, bytes <= Self.maximumOutboxScopeBytes else { throw CacheError.corruptedStore }
                let entry: OutboxEntry
                do { entry = try decoder.decode(OutboxEntry.self,from:Data(bytes:ptr,count:n)) } catch { throw CacheError.corruptedStore }
                let id = entry.head.mutation.draft.id
                if let prior = previousZone {
                    guard sameBytes(prior.0,id.zoneName),sameBytes(prior.1,id.zoneOwnerName) else {throw CacheError.corruptedStore}
                } else {previousZone=(id.zoneName,id.zoneOwnerName)}
                let structuralScope = try CacheScope(container:"migration",environment:.development,accountRecordName:"migration",zoneName:id.zoneName,zoneOwnerName:id.zoneOwnerName)
                try entry.validate(in:structuralScope)
                guard sameBytes(name,id.recordName),sameBytes(type,entry.head.mutation.draft.recordType), entry.stateCode == sqlite3_column_int(query,3) else { throw CacheError.corruptedStore }
                let head = DurableWriteGroup(id:UUID(),members:[.init(mutation:entry.head.mutation,base:.confirmed(entry.head.base))],state:entry.head.state,attempts:entry.head.attempts)
                _ = try insertGroup(scopeKey:scopeKey,group:head,scope:structuralScope)
                if let tail = entry.tail {
                    let successor = DurableWriteGroup(id:UUID(),members:[.init(mutation:tail,base:.after(entry.head.mutation.revision))],state:.queued,attempts:0)
                    _ = try insertGroup(scopeKey:scopeKey,group:successor,scope:structuralScope)
                }
            }
            try execute("DROP TABLE pending_writes")
            try execute("PRAGMA user_version=4")
        }
    }

    private func encodeGroup(_ group: DurableWriteGroup, scope: CacheScope) throws -> Data {
        try group.validate(in:scope)
        let data = try encoder.encode(group)
        guard data.count <= Self.maximumOutboxRecordBytes else { throw CacheError.limitExceeded }
        return data
    }

    private func insertMemberIndex(scopeKey:String, sequence:Int64, members:[GroupMember]) throws {
        let stmt = try statement("INSERT INTO pending_members(sequence,scope,record_name,record_type,revision) VALUES(?,?,?,?,?)")
        defer { sqlite3_finalize(stmt) }
        for member in members {
            try require(sqlite3_bind_int64(stmt,1,sequence));try bind(scopeKey,to:2,stmt)
            try bind(member.mutation.draft.id.recordName,to:3,stmt);try bind(member.mutation.draft.recordType,to:4,stmt)
            try bind(member.mutation.revision.uuidString,to:5,stmt)
            try require(sqlite3_step(stmt),SQLITE_DONE);try require(sqlite3_reset(stmt));try require(sqlite3_clear_bindings(stmt))
        }
    }

    private func insertGroup(scopeKey:String,group:DurableWriteGroup,scope:CacheScope) throws -> Int64 {
        let data = try encodeGroup(group,scope:scope)
        let stmt = try statement("INSERT INTO pending_groups(scope,group_id,state,payload) VALUES(?,?,?,?)")
        defer { sqlite3_finalize(stmt) }
        try bind(scopeKey,to:1,stmt);try bind(group.id.uuidString,to:2,stmt);try require(sqlite3_bind_int(stmt,3,group.stateCode))
        try require(data.withUnsafeBytes { sqlite3_bind_blob(stmt,4,$0.baseAddress,Int32(data.count),transient) })
        try require(sqlite3_step(stmt),SQLITE_DONE)
        let sequence = sqlite3_last_insert_rowid(db)
        try insertMemberIndex(scopeKey:scopeKey,sequence:sequence,members:group.members)
        return sequence
    }

    private func replaceGroup(scope:CacheScope,stored:StoredGroup,group:DurableWriteGroup) throws {
        guard group.id == stored.group.id else { throw CacheError.outboxChanged }
        let data = try encodeGroup(group,scope:scope)
        let stmt = try statement("UPDATE pending_groups SET state=?,payload=? WHERE sequence=? AND scope=? AND group_id=?")
        defer { sqlite3_finalize(stmt) }
        try require(sqlite3_bind_int(stmt,1,group.stateCode));try require(data.withUnsafeBytes { sqlite3_bind_blob(stmt,2,$0.baseAddress,Int32(data.count),transient) })
        try require(sqlite3_bind_int64(stmt,3,stored.sequence));try bind(scope.storageKey,to:4,stmt);try bind(group.id.uuidString,to:5,stmt)
        try require(sqlite3_step(stmt),SQLITE_DONE);guard sqlite3_changes(db)==1 else { throw CacheError.outboxChanged }
        try deleteMemberIndex(scope:scope,sequence:stored.sequence)
        try insertMemberIndex(scopeKey:scope.storageKey,sequence:stored.sequence,members:group.members)
    }

    private func deleteMemberIndex(scope:CacheScope,sequence:Int64) throws {
        let stmt = try statement("DELETE FROM pending_members WHERE sequence=? AND scope=?")
        defer { sqlite3_finalize(stmt) }
        try require(sqlite3_bind_int64(stmt,1,sequence));try bind(scope.storageKey,to:2,stmt);try require(sqlite3_step(stmt),SQLITE_DONE)
    }

    private func removeGroup(scope:CacheScope,stored:StoredGroup) throws {
        try deleteMemberIndex(scope:scope,sequence:stored.sequence)
        let stmt = try statement("DELETE FROM pending_groups WHERE sequence=? AND scope=? AND group_id=?")
        defer { sqlite3_finalize(stmt) }
        try require(sqlite3_bind_int64(stmt,1,stored.sequence));try bind(scope.storageKey,to:2,stmt);try bind(stored.group.id.uuidString,to:3,stmt)
        try require(sqlite3_step(stmt),SQLITE_DONE);guard sqlite3_changes(db)==1 else { throw CacheError.outboxChanged }
    }

    private struct MemberIndex: Hashable {
        let sequence:Int64, name:String, type:String, revision:UUID
        static func ==(lhs:Self,rhs:Self)->Bool {lhs.sequence==rhs.sequence && sameBytes(lhs.name,rhs.name) && sameBytes(lhs.type,rhs.type) && lhs.revision==rhs.revision}
        func hash(into h:inout Hasher){h.combine(sequence);h.combine(Data(name.utf8));h.combine(Data(type.utf8));h.combine(revision)}
    }

    private func withReadSnapshot<T>(_ work: () throws -> T) throws -> T {
        if sqlite3_get_autocommit(db) == 0 { return try work() }
        try execute("BEGIN")
        do { let result = try work(); try execute("COMMIT"); return result }
        catch { try? execute("ROLLBACK"); throw error }
    }

    private func readGroups(scope:CacheScope) throws -> [StoredGroup] {
        try withReadSnapshot { try readGroupsInTransaction(scope:scope) }
    }

    private func readGroupsInTransaction(scope:CacheScope) throws -> [StoredGroup] {
        let stmt = try statement("SELECT sequence,group_id,state,payload FROM pending_groups WHERE scope=? ORDER BY sequence")
        defer { sqlite3_finalize(stmt) };try bind(scope.storageKey,to:1,stmt)
        var groups:[StoredGroup]=[], index=Set<MemberIndex>(), latest:[RecordID:(UUID,String)]=[:], revisions=Set<UUID>(), bytes=0
        while true {
            let rc=sqlite3_step(stmt);if rc==SQLITE_DONE{break};try require(rc,SQLITE_ROW)
            let sequence=sqlite3_column_int64(stmt,0), n=Int(sqlite3_column_bytes(stmt,3))
            guard sequence>0,let gid=text(stmt,1),let id=UUID(uuidString:gid),gid==id.uuidString,
                  sqlite3_column_type(stmt,2)==SQLITE_INTEGER,sqlite3_column_type(stmt,3)==SQLITE_BLOB,
                  n>0,n<=Self.maximumOutboxRecordBytes,let ptr=sqlite3_column_blob(stmt,3) else {throw CacheError.corruptedStore}
            bytes += n;guard bytes<=Self.maximumGroupScopeBytes else {throw CacheError.corruptedStore}
            let group:DurableWriteGroup
            do {group=try decoder.decode(DurableWriteGroup.self,from:Data(bytes:ptr,count:n));try group.validate(in:scope)} catch {throw CacheError.corruptedStore}
            guard group.id==id,group.stateCode==sqlite3_column_int(stmt,2) else {throw CacheError.corruptedStore}
            for member in group.members {
                let draft=member.mutation.draft,rev=member.mutation.revision
                guard revisions.insert(rev).inserted else {throw CacheError.corruptedStore}
                switch member.base {
                case .after(let previous):guard let prior=latest[draft.id],prior.0==previous,sameBytes(prior.1,draft.recordType) else {throw CacheError.corruptedStore}
                case .confirmed,.unverifiedCreation:guard latest[draft.id]==nil else {throw CacheError.corruptedStore}
                }
                latest[draft.id]=(rev,draft.recordType)
                index.insert(.init(sequence:sequence,name:draft.id.recordName,type:draft.recordType,revision:rev))
            }
            guard index.count<=Self.maximumGroupMembersPerScope,latest.count<=CloudKitStash.maximumPendingRecords else {throw CacheError.corruptedStore}
            groups.append(.init(sequence:sequence,group:group))
        }
        let members=try statement("SELECT sequence,record_name,record_type,revision FROM pending_members WHERE scope=?")
        defer{sqlite3_finalize(members)};try bind(scope.storageKey,to:1,members)
        while true {
            let rc=sqlite3_step(members);if rc==SQLITE_DONE{break};try require(rc,SQLITE_ROW)
            guard let name=text(members,1),let type=text(members,2),let rev=text(members,3),let revision=UUID(uuidString:rev),rev==revision.uuidString,
                  index.remove(.init(sequence:sqlite3_column_int64(members,0),name:name,type:type,revision:revision)) != nil else {throw CacheError.corruptedStore}
        }
        guard index.isEmpty else {throw CacheError.corruptedStore}
        return groups
    }

    private func projections(_ groups:[StoredGroup])->[RecordID:PendingRecord] {
        var result:[RecordID:PendingRecord]=[:], states:[UUID:PendingState]=[:]
        for stored in groups {
            let group=stored.group
            var state=group.state
            for member in group.members {
                if case .after(let prior)=member.base,let previous=states[prior] {
                    if case .conflict=previous {state=previous;break}
                    if previous == .reconciling {state = .reconciling}
                }
            }
            for member in group.members {
                let mutation=member.mutation
                states[mutation.revision]=state
                result[mutation.draft.id] = .init(draft:mutation.draft,revision:mutation.revision,state:state)
            }
        }
        return result
    }

    func pendingProjection(scope:CacheScope,id:RecordID) throws -> PendingRecord? {
        projections(try readGroups(scope:scope))[id]
    }

    // The coordinator chooses the first dependency-ready group by local FIFO.
    // Legacy singleton logic is kept separate; a multi-member group can never
    // be returned by the singleton selector.
    /// A later atomic group may depend on a chain of ordinary singleton
    /// revisions. Such a chain cannot rebase that group from value equality
    /// alone, even though legacy standalone singleton convergence is allowed.
    func requiresCausalAck(scope:CacheScope,revision:UUID) throws -> Bool {
        var reachable:Set<UUID>=[revision]
        for stored in try readGroups(scope:scope) {
            let group=stored.group
            let depends=group.members.contains { member in
                if case .after(let prior)=member.base {return reachable.contains(prior)}
                return false
            }
            guard depends else {continue}
            if group.members.count>1 {return true}
            reachable.formUnion(group.members.map(\.mutation.revision))
        }
        return false
    }

    func atomicGroupReceipt(scope:CacheScope,id:RecordID,revision:UUID,lease:UUID) throws -> LocalAtomicGroupReceipt? {
        guard let group=try readGroups(scope:scope).first(where:{entry in
            entry.group.members.count>1 && entry.group.members.contains{$0.mutation.draft.id==id && $0.mutation.revision==revision}
        })?.group else {return nil}
        let revisions=Dictionary(uniqueKeysWithValues:group.members.map{($0.mutation.draft.id,$0.mutation.revision)})
        return .init(groupID:group.id,memberRevisions:revisions,scopeKey:scope.storageKey,lease:lease)
    }

    func atomicGroupStatus(scope:CacheScope,receipt:LocalAtomicGroupReceipt) throws -> LocalAtomicGroupStatus {
        try atomicGroupStatus(groups:readGroups(scope:scope),receipt:receipt)
    }

    private func atomicGroupStatus(groups:[StoredGroup],receipt:LocalAtomicGroupReceipt) throws -> LocalAtomicGroupStatus {
        var states:[UUID:PendingState]=[:]
        for stored in groups {
            let group=stored.group
            var state=group.state
            for member in group.members {
                if case .after(let prior)=member.base,let previous=states[prior] {
                    if case .conflict=previous {state=previous;break}
                    if previous == .reconciling {state = .reconciling}
                }
            }
            for member in group.members {states[member.mutation.revision]=state}
            if group.id==receipt.groupID {
                let revisions=Dictionary(uniqueKeysWithValues:group.members.map{($0.mutation.draft.id,$0.mutation.revision)})
                guard group.members.count>1,revisions==receipt.memberRevisions else {throw CacheError.staleLocalRevision}
                let failures=Dictionary(uniqueKeysWithValues:group.members.compactMap{member in
                    group.memberFailures?[member.mutation.revision].map{(member.mutation.draft.id,$0)}
                })
                return .pending(state:state,memberFailures:failures)
            }
        }
        return .notPending
    }

    func discardAtomicGroup(scope:CacheScope,receipt:LocalAtomicGroupReceipt) throws {
        try transaction {
            let groups=try readGroups(scope:scope)
            guard let stored=groups.first(where:{$0.group.id==receipt.groupID}),
                  case .pending(let state,_)=try atomicGroupStatus(groups:groups,receipt:receipt) else {throw CacheError.outboxChanged}
            guard state != .reconciling,stored.group.state != .reconciling else {throw CacheError.pendingWork}
            let own=Set(stored.group.members.map(\.mutation.revision))
            // Never discard a predecessor of surviving local work; otherwise
            // its dependent would lose the exact base revision. Remove leaf
            // groups from the tail instead, only with explicit exact receipts.
            guard !groups.contains(where:{other in other.sequence>stored.sequence && other.group.members.contains{member in
                if case .after(let prior)=member.base {return own.contains(prior)};return false
            }}) else {throw CacheError.pendingWork}
            try removeGroup(scope:scope,stored:stored)
            try applyRows(table:.records,scope:scope,saved:[],deleted:stored.group.members.map(\.mutation.draft.id),verifiedAt:.distantPast)
            try resetCheckpointAfterDirectChange(scope:scope)
        }
    }

    func groupMemberFailures(scope:CacheScope,groupID:UUID) throws -> [UUID:GroupMemberFailure]? {
        try readGroups(scope:scope).first(where:{$0.group.id==groupID})?.group.memberFailures
    }

    func nextReadyGroup(scope:CacheScope) throws -> DurableWriteGroup? {
        try readGroups(scope:scope).first(where:{$0.group.ready})?.group
    }

    func nextPending(scope:CacheScope) throws -> OutboxEntry? {
        guard let stored=try readGroups(scope:scope).first(where:{$0.group.members.count==1 && $0.group.ready}),
              let member=stored.group.members.first,case .confirmed(let base)=member.base else {return nil}
        return .init(head:.init(mutation:member.mutation,base:base,state:stored.group.state,attempts:stored.group.attempts))
    }

    func pendingCounts(scope:CacheScope) throws -> (count:Int,conflicts:Int) {
        let values=projections(try readGroups(scope:scope)).values
        return (values.count,values.reduce(0){n,v in if case .conflict=v.state{return n+1};return n})
    }

    private func latestMember(_ groups:[StoredGroup],id:RecordID)->(StoredGroup,GroupMember)? {
        for stored in groups.reversed() {if let member=stored.group.members.first(where:{$0.mutation.draft.id==id}){return(stored,member)}}
        return nil
    }

    private func checkExpectation(scope:CacheScope,id:RecordID,expectation:LocalSaveExpectation,absent:Bool,groups:[StoredGroup]) throws {
        let previous=latestMember(groups,id:id)
        switch expectation {
        case .pending(let revision):guard previous?.1.mutation.revision==revision else {throw CacheError.staleLocalRevision}
        case .confirmed(let tag):guard previous==nil,let current=try record(scope:scope,id:id)?.snapshot.changeTag,sameBytes(current,tag) else {throw CacheError.staleLocalRevision}
        case .absent:guard previous==nil,try record(scope:scope,id:id)==nil,absent else {throw CacheError.unverifiedWriteBase}
        }
    }

    func checkExpectation(scope:CacheScope,id:RecordID,expectation:LocalSaveExpectation,absent:Bool) throws {
        try checkExpectation(scope:scope,id:id,expectation:expectation,absent:absent,groups:readGroups(scope:scope))
    }

    private func baseFor(scope:CacheScope,draft:RecordDraft,confirmedAbsent:Bool,groups:[StoredGroup]) throws -> GroupSaveBase {
        if let (_,prior)=latestMember(groups,id:draft.id) {
            guard sameBytes(prior.mutation.draft.recordType,draft.recordType) else {throw CacheError.invalidRecord}
            return .after(prior.mutation.revision)
        }
        if let current=try record(scope:scope,id:draft.id)?.snapshot {
            guard sameBytes(current.recordType,draft.recordType),current.changeTag != nil else {throw CacheError.unverifiedWriteBase}
            return .confirmed(.existing(current))
        }
        guard confirmedAbsent else {throw CacheError.unverifiedWriteBase}
        return .confirmed(.confirmedAbsent)
    }

    private func validateBudget(scope:CacheScope,groups:[StoredGroup]) throws {
        var participants=0,bytes=0,ids=Set<RecordID>()
        for entry in groups {participants += entry.group.members.count;bytes += try encodeGroup(entry.group,scope:scope).count;ids.formUnion(entry.group.members.map{ $0.mutation.draft.id })}
        guard participants<=Self.maximumGroupMembersPerScope,bytes<=Self.maximumGroupScopeBytes,ids.count<=CloudKitStash.maximumPendingRecords else {throw CacheError.limitExceeded}
    }

    func enqueue(scope:CacheScope,draft:RecordDraft,confirmedAbsent:Bool,expectation:LocalSaveExpectation?) throws -> SaveReceipt {
        let mutation=PendingMutation(revision:UUID(),draft:draft)
        guard try encoder.encode(draft).count<=Self.maximumPayload else {throw CacheError.limitExceeded}
        try transaction {
            var groups=try readGroups(scope:scope)
            if let expectation {try checkExpectation(scope:scope,id:draft.id,expectation:expectation,absent:confirmedAbsent,groups:groups)}
            if let (prior,member)=latestMember(groups,id:draft.id),prior.group.members.count==1,prior.group.state == .queued {
                // The latest never-dispatched singleton has no descendants
                // for its only ID. Preserve v3 coalescing, including tail.
                guard sameBytes(member.mutation.draft.recordType,draft.recordType) else {throw CacheError.invalidRecord}
                var replacement=prior.group;replacement.members=[.init(mutation:mutation,base:member.base,ancestor:member.ancestor)]
                guard let i=groups.firstIndex(where:{$0.sequence==prior.sequence}) else {throw CacheError.corruptedStore}
                groups[i].group=replacement;try validateBudget(scope:scope,groups:groups)
                try replaceGroup(scope:scope,stored:prior,group:replacement)
            } else {
                let base=try baseFor(scope:scope,draft:draft,confirmedAbsent:confirmedAbsent,groups:groups)
                let ancestor = latestMember(groups,id:draft.id).map { ConflictAncestor.record($0.1.mutation.draft) }
                let group=DurableWriteGroup(id:UUID(),members:[.init(mutation:mutation,base:base,ancestor:ancestor)],state:.queued,attempts:0)
                try validateBudget(scope:scope,groups:groups + [.init(sequence:0,group:group)])
                _=try insertGroup(scopeKey:scope.storageKey,group:group,scope:scope)
            }
        }
        return .init(id:draft.id,revision:mutation.revision)
    }

    /// Internal phase-1 admission primitive. Multi-member groups remain
    /// deliberately unreachable from the public SDK facade until the atomic
    /// transport/reconciliation phase can guarantee whole-group delivery.
    func enqueueGroup(scope:CacheScope,intents:[GroupSaveIntent]) throws -> GroupSaveReceipt {
        guard (2...CloudKitStash.maximumBatch).contains(intents.count) else {throw CacheError.limitExceeded}
        var receipt:GroupSaveReceipt?
        try transaction {
            let groups=try readGroups(scope:scope);var ids=Set<RecordID>(),members:[GroupMember]=[]
            for intent in intents {
                try intent.draft.validate(in:scope)
                guard ids.insert(intent.draft.id).inserted else {throw CacheError.duplicateIdentifier}
                let prior = latestMember(groups,id:intent.draft.id)
                let cached = try record(scope:scope,id:intent.draft.id)
                let unknownCreation = intent.allowUnverifiedCreation && intent.expectation == .absent && !intent.confirmedAbsent &&
                    prior == nil && cached == nil
                let base: GroupSaveBase
                if unknownCreation { base = .unverifiedCreation }
                else {
                    try checkExpectation(scope:scope,id:intent.draft.id,expectation:intent.expectation,absent:intent.confirmedAbsent,groups:groups)
                    base = try baseFor(scope:scope,draft:intent.draft,confirmedAbsent:intent.confirmedAbsent,groups:groups)
                }
                let ancestor: ConflictAncestor?
                if let prior { ancestor = .record(prior.1.mutation.draft) }
                else if unknownCreation { ancestor = .unknown }
                else { ancestor = nil }
                members.append(.init(mutation:.init(revision:UUID(),draft:intent.draft),base:base,ancestor:ancestor,intent:intent.intent))
            }
            let group=DurableWriteGroup(id:UUID(),members:members,state:.queued,attempts:0)
            // Conservative envelope bound; no group is split at admission.
            guard try encodeGroup(group,scope:scope).count<=Self.maximumPayload else {throw CacheError.limitExceeded}
            try validateBudget(scope:scope,groups:groups + [.init(sequence:0,group:group)])
            _=try insertGroup(scopeKey:scope.storageKey,group:group,scope:scope)
            receipt = .init(groupID:group.id,revisions:Dictionary(uniqueKeysWithValues:members.map{($0.mutation.draft.id,$0.mutation.revision)}))
        }
        guard let receipt else {throw CacheError.corruptedStore};return receipt
    }

    private func exactSingleton(_ groups:[StoredGroup],id:RecordID,revision:UUID) throws -> StoredGroup {
        guard let stored=groups.first(where:{$0.group.members.count==1 && $0.group.members[0].mutation.draft.id==id && $0.group.members[0].mutation.revision==revision}), stored.group.ready else {throw CacheError.outboxChanged}
        return stored
    }

    func markAttempt(scope:CacheScope,id:RecordID,revision:UUID) throws -> RecordSaveRequest {
        var request:RecordSaveRequest?
        try transaction {
            let stored=try exactSingleton(readGroups(scope:scope),id:id,revision:revision)
            var group=stored.group;guard group.attempts<CloudKitStash.maximumSendAttempts,case .confirmed(let base)=group.members[0].base else {throw CacheError.limitExceeded}
            group.state = .reconciling;group.attempts += 1
            try replaceGroup(scope:scope,stored:stored,group:group)
            request = .init(revision:revision,draft:group.members[0].mutation.draft,base:base)
        }
        guard let request else {throw CacheError.corruptedStore};return request
    }

    func markConflict(scope:CacheScope,id:RecordID,revision:UUID,reason:WriteConflict) throws {
        try transaction {
            let stored=try exactSingleton(readGroups(scope:scope),id:id,revision:revision)
            var group=stored.group;group.state = .conflict(reason);try replaceGroup(scope:scope,stored:stored,group:group)
        }
    }

    func acknowledge(scope:CacheScope,id:RecordID,revision:UUID,snapshot:RecordSnapshot,now:Date) throws {
        try transaction {
            let groups=try readGroups(scope:scope),stored=try exactSingleton(groups,id:id,revision:revision)
            try acknowledgeGroupInTransaction(scope:scope,groups:groups,stored:stored,snapshots:[snapshot],now:now)
        }
    }

    // Commit attempted state before dispatching the exact immutable group.
    func markGroupAttempt(scope:CacheScope,groupID:UUID,expected:DurableWriteGroup?=nil) throws -> [RecordSaveRequest] {
        var requests:[RecordSaveRequest]=[]
        try transaction {
            let groups=try readGroups(scope:scope)
            guard let stored=groups.first(where:{$0.group.id==groupID}),stored.group.ready,stored.group.members.count>1,
                  expected == nil || stored.group == expected else {throw CacheError.outboxChanged}
            var group=stored.group;guard !group.requiresRebase, group.attempts<CloudKitStash.maximumSendAttempts,
                try encodeGroup(group,scope:scope).count<=Self.maximumPayload else {throw CacheError.limitExceeded}
            for member in group.members {
                guard case .confirmed(let base)=member.base else {throw CacheError.outboxChanged}
                requests.append(.init(revision:member.mutation.revision,draft:member.mutation.draft,base:base))
            }
            group.state = .reconciling;group.attempts += 1
            try replaceGroup(scope:scope,stored:stored,group:group)
        }
        return requests
    }

    func markGroupConflict(scope:CacheScope,groupID:UUID,reason:WriteConflict,
                           failures:[UUID:GroupMemberFailure]?=nil,expected:DurableWriteGroup?=nil) throws {
        try transaction {
            let groups=try readGroups(scope:scope)
            guard let stored=groups.first(where:{$0.group.id==groupID}),stored.group.ready,stored.group.members.count>1,
                  expected == nil || stored.group == expected else {throw CacheError.outboxChanged}
            var group=stored.group;group.state = .conflict(reason);group.memberFailures=failures;try replaceGroup(scope:scope,stored:stored,group:group)
        }
    }

    private func validateResolution(scope:CacheScope,expected:DurableWriteGroup,server:[RecordID:SaveBase]) throws {
        guard expected.ready, expected.members.count>1,
            Set(server.keys)==Set(expected.members.map(\.mutation.draft.id)) else {throw CacheError.outboxChanged}
        for member in expected.members {
            let draft=member.mutation.draft
            if case .existing(let snapshot)?=server[draft.id] {
                try snapshot.validate(in:scope)
                guard snapshot.id==draft.id,sameBytes(snapshot.recordType,draft.recordType),snapshot.changeTag != nil
                    else {throw CacheError.invalidRecord}
            }
        }
    }

    /// Caller has established exact fresh server state and proved the previous
    /// attempt did not commit. This is not an ambiguous-outcome recovery path.
    func rebaseGroup(scope:CacheScope,expected:DurableWriteGroup,merged:[RecordDraft],server:[RecordID:SaveBase]) throws {
        try transaction {
            var groups=try readGroups(scope:scope)
            guard let i=groups.firstIndex(where:{$0.group==expected}) else {throw CacheError.outboxChanged}
            try validateResolution(scope:scope,expected:expected,server:server)
            guard (expected.mergeAttempts ?? 0)<DurableWriteGroup.maximumMergeAttempts,
                merged.count==expected.members.count else {throw CacheError.limitExceeded}
            var drafts:[RecordID:RecordDraft]=[:]
            for draft in merged {
                try draft.validate(in:scope)
                guard drafts.updateValue(draft,forKey:draft.id)==nil else {throw CacheError.duplicateIdentifier}
            }
            var group=expected
            for j in group.members.indices {
                let member=group.members[j],id=member.mutation.draft.id
                guard let draft=drafts[id],sameBytes(draft.recordType,member.mutation.draft.recordType),let base=server[id]
                    else {throw CacheError.invalidRecord}
                group.members[j].mutation = .init(revision:member.mutation.revision,draft:draft)
                group.members[j].base = .confirmed(base)
                group.members[j].ancestor = nil
            }
            group.state = .queued;group.attempts=0;group.memberFailures=nil
            group.mergeAttempts=(expected.mergeAttempts ?? 0)+1
            let prior=Dictionary(uniqueKeysWithValues:expected.members.map{($0.mutation.revision,$0.mutation.draft)})
            // Before changing a predecessor's draft, retain the ancestor of any
            // legacy dependent group lacking explicit ancestor evidence.
            for k in groups.indices where k>i {
                let old=groups[k];var replacement=old.group;var changed=false
                for j in replacement.members.indices {
                    if case .after(let revision)=replacement.members[j].base,
                       let ancestor=prior[revision],replacement.members[j].ancestor==nil {
                        replacement.members[j].ancestor = .record(ancestor);changed=true
                    }
                }
                if changed {groups[k].group=replacement;try replaceGroup(scope:scope,stored:old,group:replacement)}
            }
            let old=groups[i];groups[i].group=group
            try validateBudget(scope:scope,groups:groups)
            try replaceGroup(scope:scope,stored:old,group:group)
        }
    }

    /// Resolve this exact group to observed server state; no forged ACK. Keep
    /// dependent operations with their original ancestor so their own handler
    /// must explicitly evaluate any divergence before another send.
    func useServerGroup(scope:CacheScope,expected:DurableWriteGroup,server:[RecordID:SaveBase],now:Date) throws {
        try transaction {
            let groups=try readGroups(scope:scope)
            guard let stored=groups.first(where:{$0.group==expected}),now.timeIntervalSince1970.isFinite
                else {throw CacheError.outboxChanged}
            try validateResolution(scope:scope,expected:expected,server:server)
            let prior=Dictionary(uniqueKeysWithValues:expected.members.map{($0.mutation.revision,$0.mutation.draft)})
            var remaining=groups.filter{$0.sequence != stored.sequence}
            for i in remaining.indices where remaining[i].sequence>stored.sequence {
                let old=remaining[i];var replacement=old.group;var changed=false
                for j in replacement.members.indices {
                    if case .after(let revision)=replacement.members[j].base,let draft=prior[revision] {
                        guard replacement.members.count>1,let base=server[draft.id] else {throw CacheError.pendingWork}
                        if replacement.members[j].ancestor==nil {replacement.members[j].ancestor = .record(draft)}
                        replacement.members[j].base = .confirmed(base);changed=true
                    }
                }
                if changed {remaining[i].group=replacement;try replaceGroup(scope:scope,stored:old,group:replacement)}
            }
            var saved:[RecordSnapshot]=[],deleted:[RecordID]=[]
            for (id,base) in server {
                switch base {
                case .existing(let row): saved.append(row)
                case .confirmedAbsent: deleted.append(id)
                }
            }
            try applyRows(table:.records,scope:scope,saved:saved,deleted:deleted,verifiedAt:now)
            try resetCheckpointAfterDirectChange(scope:scope)
            try removeGroup(scope:scope,stored:stored)
            try validateBudget(scope:scope,groups:remaining)
        }
    }

    // Whole-group local ACK primitive, not a transport acknowledgment proof.
    // Caller must have independently verified every authoritative response.
    func acknowledgeGroup(scope:CacheScope,groupID:UUID,snapshots:[RecordSnapshot],now:Date,expected:DurableWriteGroup?=nil) throws {
        try transaction {
            let groups=try readGroups(scope:scope)
            guard let stored=groups.first(where:{$0.group.id==groupID}),stored.group.ready,stored.group.state == .reconciling,stored.group.members.count>1,
                  expected == nil || stored.group == expected else {throw CacheError.outboxChanged}
            try acknowledgeGroupInTransaction(scope:scope,groups:groups,stored:stored,snapshots:snapshots,now:now)
        }
    }

    private func acknowledgeGroupInTransaction(scope:CacheScope,groups:[StoredGroup],stored:StoredGroup,snapshots:[RecordSnapshot],now:Date) throws {
        guard snapshots.count==stored.group.members.count,now.timeIntervalSince1970.isFinite else {throw CacheError.invalidRecord}
        var exact:[RecordID:RecordSnapshot]=[:]
        for snapshot in snapshots {try snapshot.validate(in:scope);guard exact.updateValue(snapshot,forKey:snapshot.id)==nil else {throw CacheError.duplicateIdentifier}}
        var acknowledged:[UUID:RecordSnapshot]=[:]
        for member in stored.group.members {
            guard let snapshot=exact[member.mutation.draft.id],member.mutation.draft.matches(snapshot),let tag=snapshot.changeTag else {throw CacheError.invalidRecord}
            if stored.group.members.count>1,case .confirmed(.existing(let original))=member.base {
                guard let oldTag=original.changeTag,!sameBytes(oldTag,tag) else {throw CacheError.invalidRecord}
            }
            acknowledged[member.mutation.revision]=snapshot
        }
        try applyRows(table:.records,scope:scope,saved:snapshots,deleted:[],verifiedAt:now)
        try resetCheckpointAfterDirectChange(scope:scope)
        var remaining=groups.filter{$0.sequence != stored.sequence}
        for i in remaining.indices where remaining[i].sequence>stored.sequence {
            let old=remaining[i];var replacement=old.group;var changed=false
            for j in replacement.members.indices {
                if case .after(let prior)=replacement.members[j].base,let snapshot=acknowledged[prior] {
                    replacement.members[j].base = .confirmed(.existing(snapshot));changed=true
                    if replacement.members.count == 1, replacement.requiresRebase {
                        replacement.state = .conflict(.serverChanged)
                    }
                }
            }
            if changed {remaining[i].group=replacement;try replaceGroup(scope:scope,stored:old,group:replacement)}
        }
        try removeGroup(scope:scope,stored:stored)
        try validateBudget(scope:scope,groups:remaining)
    }

    func discardPending(scope:CacheScope,id:RecordID,expectedLatest:UUID) throws {
        try transaction {
            let groups=try readGroups(scope:scope)
            guard latestMember(groups,id:id)?.1.mutation.revision==expectedLatest else {throw CacheError.outboxChanged}
            let chain=groups.filter{$0.group.members.contains(where:{$0.mutation.draft.id==id})}
            // Never discard only one member of a group. The public legacy
            // discard operation remains valid for singleton-only chains.
            guard chain.allSatisfy({$0.group.members.count==1 && $0.group.state != .reconciling}) else {throw CacheError.pendingWork}
            for stored in chain {try removeGroup(scope:scope,stored:stored)}
            try applyRows(table:.records,scope:scope,saved:[],deleted:[id],verifiedAt:.distantPast)
            try resetCheckpointAfterDirectChange(scope:scope)
        }
    }

    func effectiveIDs(scope:CacheScope,type:String,after:String?,limit:Int) throws -> [RecordID] {
        try withReadSnapshot { try effectiveIDsInTransaction(scope:scope,type:type,after:after,limit:limit) }
    }

    private func effectiveIDsInTransaction(scope:CacheScope,type:String,after:String?,limit:Int) throws -> [RecordID] {
        // Validate the participant index before using it for a visible page.
        _=try readGroupsInTransaction(scope:scope)
        let stmt=try statement("""
            SELECT r.record_name FROM records r WHERE r.scope=? AND r.record_type=? AND r.record_name>?
              AND NOT EXISTS(SELECT 1 FROM pending_members p WHERE p.scope=r.scope AND p.record_name=r.record_name)
            UNION
            SELECT p.record_name FROM pending_members p WHERE p.scope=? AND p.record_type=? AND p.record_name>?
              AND NOT EXISTS(SELECT 1 FROM pending_members newer WHERE newer.scope=p.scope AND newer.record_name=p.record_name AND newer.sequence>p.sequence)
            ORDER BY record_name LIMIT ?
            """)
        defer{sqlite3_finalize(stmt)}
        for first in [Int32(1),Int32(4)] {try bind(scope.storageKey,to:first,stmt);try bind(type,to:first+1,stmt);try bind(after ?? "",to:first+2,stmt)}
        try require(sqlite3_bind_int(stmt,7,Int32(limit)));var ids:[RecordID]=[]
        while true {let rc=sqlite3_step(stmt);if rc==SQLITE_DONE{return ids};try require(rc,SQLITE_ROW)
            guard let name=text(stmt,0),validIdentifier(name) else {throw CacheError.corruptedStore}
            ids.append(.init(recordName:name,zoneName:scope.zoneName,zoneOwnerName:scope.zoneOwnerName))}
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
