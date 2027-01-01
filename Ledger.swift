import Foundation
import SQLite3
import CryptoKit

func fingerprint(_ data: Data) -> String {
    Data(SHA256.hash(data: data)).base64EncodedString()
}

// Replace both indexes and their change cursor together. Never infer a receipt
// from this disposable snapshot, or a reusable version from an old receipt.
struct ScanCache: Codable {
    var quick: QuickBaseline?
    var sources = [String: SourceIdentity]()
    var resources = [String: OriginalEvidence]()
    var cursor: Data?
}

struct QuickBaseline: Codable {
    let generation: UUID
    let exact: [String: String]
    let components: Set<String>
    let held: Set<String>
    let unreadable: Int

    init(index: LibraryIndex, held: Set<String>) {
        generation = UUID()
        var verified = [String: String]()
        for (id, evidence) in index.baseline where evidence.valid {
            verified[evidence.hashes.joined(separator: ":")] = fingerprint(Data(id.utf8))
        }
        exact = verified
        components = index.components
        self.held = held
        unreadable = index.unreadable
    }
}

struct QuickRecords {
    var known = Set<String>()
    var held = Set<String>()
    var components = Set<String>()
    var blocked = Set<String>()
}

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
              CREATE TABLE IF NOT EXISTS preflight_v1(slot INTEGER PRIMARY KEY CHECK(slot=1), snapshot TEXT NOT NULL);
              CREATE TABLE IF NOT EXISTS scoped_imports_v1(identity TEXT PRIMARY KEY, generation TEXT NOT NULL, proof TEXT NOT NULL);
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

    func hiddenTarget(_ identity: String, baseline: QuickBaseline) throws -> String? {
        guard let asset = try lookup(identity), !asset.isEmpty else { return nil }
        let proof = try query("SELECT proof FROM scoped_imports_v1 WHERE identity=? AND generation=?",
                              [identity, baseline.generation.uuidString])
        if let stored = baseline.exact[identity] {
            guard stored == fingerprint(Data(asset.utf8)) else { return nil }
        } else {
            guard proof == fingerprint(Data("\(identity)\0\(asset)".utf8)) else { return nil }
        }
        return asset
    }

    func snapshot() throws -> ScanCache {
        try checkedSnapshot() ?? ScanCache()
    }

    func checkedSnapshot() throws -> ScanCache? {
        guard let text = try query("SELECT snapshot FROM preflight_v1 WHERE slot=1", []) else { return nil }
        guard let payload = Data(base64Encoded: String(text.dropFirst(44))),
              fingerprint(payload) == text.prefix(44),
              let cache = try? JSONDecoder().decode(ScanCache.self, from: payload)
        else { return nil }
        return cache
    }

    func publish(_ cache: ScanCache) throws {
        let payload = try JSONEncoder().encode(cache)
        try Task.checkCancellation()
        _ = try query("INSERT OR REPLACE INTO preflight_v1 VALUES (1,?)",
                      [fingerprint(payload) + payload.base64EncodedString()])
    }
    func records(_ baseline: QuickBaseline, targetedOnly: Bool = false) throws -> QuickRecords {
        func parts(_ identity: String) throws -> [String] {
            let values = identity.components(separatedBy: ":")
            guard (1...2).contains(values.count), values.allSatisfy({ Data(base64Encoded: $0)?.count == 32 })
            else { throw SyncError.needsDeep }
            return values
        }
        var records = QuickRecords(known: Set(baseline.exact.keys), held: baseline.held,
                                   components: baseline.components)
        // Hidden checks require a positive scoped receipt and fresh target evidence,
        // never a negative inference from the absence of library matches.
        guard targetedOnly || baseline.unreadable == 0 || !records.known.isEmpty,
              try query("""
                  SELECT s.identity FROM scoped_imports_v1 s LEFT JOIN imports i ON s.identity=i.identity
                  WHERE s.generation=? AND i.identity IS NULL LIMIT 1
                  """, [baseline.generation.uuidString]) == nil else { throw SyncError.needsDeep }
        for identity in records.known {
            try Task.checkCancellation()
            guard try records.components.isSuperset(of: parts(identity)) else { throw SyncError.needsDeep }
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
            SELECT i.identity,i.asset,s.generation,s.proof FROM imports i
            LEFT JOIN scoped_imports_v1 s ON i.identity=s.identity
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SyncError.storage }
        while true {
            try Task.checkCancellation()
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return records }
            guard step == SQLITE_ROW, let key = sqlite3_column_text(stmt, 0),
                  let value = sqlite3_column_text(stmt, 1) else { throw SyncError.needsDeep }
            let identity = String(cString: key)
            let asset = String(cString: value)
            let hashes = try parts(identity)
            records.components.formUnion(hashes)
            let bound = sqlite3_column_text(stmt, 2).map { String(cString: $0) } == baseline.generation.uuidString &&
                sqlite3_column_text(stmt, 3).map { String(cString: $0) } == fingerprint(Data("\(identity)\0\(asset)".utf8))
            if !asset.isEmpty && (bound || baseline.exact[identity] == fingerprint(Data(asset.utf8))) {
                records.known.insert(identity)
            } else {
                records.blocked.formUnion(hashes)
            }
        }
    }

    func save(_ identity: String, asset: String, generation: UUID? = nil) throws {
        guard let generation, !asset.isEmpty else {
            _ = try query("INSERT OR REPLACE INTO imports VALUES (?,?)", [identity, asset])
            return
        }
        _ = try query("BEGIN IMMEDIATE", [])
        do {
            _ = try query("INSERT OR REPLACE INTO imports VALUES (?,?)", [identity, asset])
            _ = try query("INSERT OR REPLACE INTO scoped_imports_v1 VALUES (?,?,?)",
                          [identity, generation.uuidString, fingerprint(Data("\(identity)\0\(asset)".utf8))])
            _ = try query("COMMIT", [])
        } catch {
            _ = try query("ROLLBACK", [])
            throw error
        }
    }
    func rejected(_ identity: String) throws {
        _ = try query("DELETE FROM imports WHERE identity=? AND asset=''", [identity])
    }
}
