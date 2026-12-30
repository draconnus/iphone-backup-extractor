import Foundation
import SQLite3

// Hold the exclusive lock across preflight, confirmation and import, including
// cleanup after a prior process quit with an asset in flight.
final class Ledger {
    private var lock: Int32 = -1
    private var db: OpaquePointer?
    private let staging: URL
    private let fm = FileManager.default

    init(parent: URL, outside backup: URL) throws {
        let base = try physicalFolder(parent)
        let folder = base.appendingPathComponent("local.photoextractor.macos")
        staging = folder.appendingPathComponent("SyncStage")
        var relation = FileManager.URLRelationship.other
        try fm.getRelationship(&relation, ofDirectoryAt: backup, toItemAt: base)
        guard relation == .other else { throw SyncError.storage }
        guard mkdir(folder.path, 0o700) == 0 || errno == EEXIST else { throw SyncError.storage }
        lock = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw SyncError.busy }
        try fm.getRelationship(&relation, ofDirectoryAt: backup, toItemAt: folder)
        guard relation == .other else { throw SyncError.storage }
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(folder.appendingPathComponent("sync.sqlite").path, &db, flags, nil) == SQLITE_OK,
              sqlite3_exec(db, """
              PRAGMA synchronous=FULL;
              CREATE TABLE IF NOT EXISTS imports(identity TEXT PRIMARY KEY, asset TEXT NOT NULL);
              """, nil, nil, nil) == SQLITE_OK else { throw SyncError.storage }
        if fm.fileExists(atPath: staging.path) {
            try fm.getRelationship(&relation, ofDirectoryAt: staging, toItemAt: backup)
            guard relation == .other else { throw SyncError.storage }
            try fm.removeItem(at: staging)
        }
        guard mkdir(staging.path, 0o700) == 0 else { throw SyncError.storage }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = staging
        try directory.setResourceValues(values)
    }

    deinit {
        sqlite3_close(db)
        if lock >= 0 { close(lock) }
    }

    func withFiles<T>(_ files: [Media], stage: (Media, URL) async throws -> Staged,
                      body: ([Staged]) async throws -> T) async throws -> T {
        let directory = staging.appendingPathComponent(UUID().uuidString)
        guard mkdir(directory.path, 0o700) == 0 else { throw SyncError.storage }
        let result: T
        do {
            var parts = [Staged]()
            for file in files {
                try Task.checkCancellation()
                let ext = (file.name as NSString).pathExtension
                let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
                parts.append(try await stage(file, url))
            }
            result = try await body(parts)
        } catch {
            do { try fm.removeItem(at: directory) } catch { throw SyncError.storage }
            throw error
        }
        do { try fm.removeItem(at: directory) } catch { throw SyncError.storage }
        return result
    }

    private func query(_ sql: String, _ parameters: [String]) throws -> String? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SyncError.storage }
        for (index, value) in parameters.enumerated() {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(stmt, Int32(index + 1), value, -1, transient) == SQLITE_OK else { throw SyncError.storage }
        }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            guard let text = sqlite3_column_text(stmt, 0) else { throw SyncError.storage }
            return String(cString: text)
        case SQLITE_DONE: return nil
        default: throw SyncError.storage
        }
    }

    func lookup(_ identity: String) throws -> String? {
        try query("SELECT asset FROM imports WHERE identity=?", [identity])
    }
    func save(_ identity: String, asset: String) throws {
        _ = try query("INSERT OR REPLACE INTO imports VALUES (?,?)", [identity, asset])
    }
    func rejected(_ identity: String) throws {
        _ = try query("DELETE FROM imports WHERE identity=? AND asset=''", [identity])
    }
}
