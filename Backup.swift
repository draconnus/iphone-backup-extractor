import Foundation
import CommonCrypto
import SQLite3

enum Problem: String, Error {
    case format = "Unsupported or damaged encrypted Finder backup. Select the folder containing Manifest.plist and Manifest.db."
    case unlock = "Cannot unlock this backup. Check the password and that the copy is complete."
    case db = "Unsupported or damaged Manifest.db. A complete, standalone Files database is required."
    case file = "Missing, inaccessible, linked or oversized file."
    case metadata = "Unsupported media record, file identifier or protection class."
    case integrity = "File length or digest check failed."
    case destination = "Choose a writable local folder outside the backup and Photos libraries."
    case write = "Sample write or readback failed. Check free space and permissions."
}

func physicalFolder(_ url: URL) throws -> URL {
    guard url.isFileURL, let path = realpath(url.path, nil) else { throw Problem.file }
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path), isDirectory: true)
}

func readLocal(_ url: URL, limit: Int = 512 << 20) throws -> Data {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
    guard fd >= 0 else { throw Problem.file }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_size > 0, info.st_size <= limit,
          let data = try handle.read(upToCount: Int(info.st_size)), data.count == info.st_size
    else { throw Problem.file }
    return data
}

func sha1(_ data: Data) -> Data {
    var digest = [UInt8](repeating: 0, count: 20)
    _ = data.withUnsafeBytes { CC_SHA1($0.baseAddress, CC_LONG(data.count), &digest) }
    return Data(digest)
}

func derive(_ input: Data, salt: Data, rounds: UInt32, prf: Int) throws -> Data {
    guard !input.isEmpty, !salt.isEmpty, (1...20_000_000).contains(rounds) else { throw Problem.format }
    var result = [UInt8](repeating: 0, count: 32)
    let status = input.withUnsafeBytes { password in
        salt.withUnsafeBytes { bytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password.bindMemory(to: Int8.self).baseAddress,
                input.count, bytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(prf), rounds, &result, 32)
        }
    }
    guard status == kCCSuccess else { throw Problem.unlock }
    return Data(result)
}

func unwrap(_ wrapped: Data, with key: Data) throws -> Data {
    guard wrapped.count == 40, key.count == 32 else { throw Problem.format }
    var result = [UInt8](repeating: 0, count: 32)
    var length = result.count
    let status = CCSymmetricKeyUnwrap(CCWrappingAlgorithm(kCCWRAPAES), CCrfc3394_iv, CCrfc3394_ivLen,
                                      Array(key), key.count, Array(wrapped), wrapped.count, &result, &length)
    guard status == kCCSuccess, length == 32 else { throw Problem.unlock }
    return Data(result)
}

func aes(_ data: Data, key: Data, operation: Int = kCCDecrypt) throws -> Data {
    guard key.count == 32, !data.isEmpty, data.count % 16 == 0 else { throw Problem.integrity }
    var result = Data(count: data.count + 16)
    var size = 0
    let status = result.withUnsafeMutableBytes { output in
        data.withUnsafeBytes { input in
            key.withUnsafeBytes { secret in
                CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), 0, secret.baseAddress, 32,
                        nil, input.baseAddress, input.count, output.baseAddress, output.count, &size)
            }
        }
    }
    guard status == kCCSuccess, size == data.count else { throw Problem.integrity }
    result.count = size
    return result
}

private extension Data {
    func number() throws -> UInt32 {
        guard count == 4 else { throw Problem.format }
        return reduce(0) { $0 << 8 | UInt32($1) }
    }
}

struct Keybag {
    private var keys = [UInt32: Data]()

    init(_ bag: Data, password: String) throws {
        var fields = [String: Data]()
        var classes = [[String: Data]]()
        var offset = 0
        while offset < bag.count {
            guard offset + 8 <= bag.count else { throw Problem.format }
            let tag = String(decoding: bag[offset..<offset+4], as: UTF8.self)
            let length = Int(try bag[offset+4..<offset+8].number())
            offset += 8
            guard offset + length <= bag.count else { throw Problem.format }
            let value = bag.subdata(in: offset..<offset+length)
            offset += length
            if tag == "UUID", fields["UUID"] != nil { classes.append([:]) }
            if classes.isEmpty { fields[tag] = value }
            else { classes[classes.count-1][tag] = value }
        }
        guard let salt = fields["SALT"], let rounds = fields["ITER"],
              let extra = fields["DPSL"], let iterations = fields["DPIC"] else { throw Problem.format }
        let first = try derive(Data(password.utf8), salt: extra, rounds: iterations.number(), prf: kCCPRFHmacAlgSHA256)
        let secret = try derive(first, salt: salt, rounds: rounds.number(), prf: kCCPRFHmacAlgSHA1)
        for entry in classes {
            guard let id = entry["CLAS"], let wrap = entry["WRAP"], try wrap.number() == 2,
                  let wrapped = entry["WPKY"] else { continue }
            keys[try id.number()] = try unwrap(wrapped, with: secret)
        }
        guard !keys.isEmpty else { throw Problem.format }
    }

    func key(_ record: Data, protection: UInt32? = nil) throws -> Data {
        guard record.count == 44 else { throw Problem.metadata }
        let index = try protection ?? Data(record.prefix(4).reversed()).number()
        guard let key = keys[index]
        else { throw Problem.metadata }
        return try unwrap(Data(record.dropFirst(4)), with: key)
    }
}

enum CatalogueDigestError: Error, Equatable {
    enum Form: String { case binary, text, number, null, unsupported }
    case absent, empty(Form), length(Form, Int), malformed(Form, Int?), mismatch

    var summary: String {
        let detail: String
        switch self {
        case .absent: detail = "absent; type and length unavailable"
        case .empty(let form): detail = "empty; \(form.rawValue); 0 bytes"
        case .length(let form, let count): detail = "unsupported length; \(form.rawValue); \(count) bytes"
        case .malformed(let form, let count):
            detail = "invalid representation; \(form.rawValue); " + (count.map { "\($0) bytes" } ?? "length unavailable")
        case .mismatch: detail = "mismatch; decoded binary; 20 bytes"
        }
        return """
        \(message)
        Stage: \(self == .mismatch ? "catalogue checksum verification" : "manifest digest parsing")
        Digest: \(detail)
        Catalogue: single record; identifier matched; encryption metadata decoded; no WAL or journal listed.
        SQLite flags not read. Photos not changed.
        """
    }

    var message: String {
        switch self {
        case .absent: return "CAT07A: Digest field absent. Try a new complete encrypted backup."
        case .empty(let type): return "CAT07B: Empty \(type.rawValue) digest (0 bytes). Try a new encrypted backup."
        case .length(let type, let count): return "CAT07C: Unsupported \(type.rawValue) digest (\(count) bytes). Share this code and length only."
        case .malformed(let type, let count):
            let length = count.map { "\($0) bytes" } ?? "length unavailable"
            return "CAT07D: Invalid \(type.rawValue) digest (\(length)). Share only this message."
        case .mismatch: return "CAT11D: SHA-1 digest mismatch (20 decoded bytes). Recopy the entire backup."
        }
    }
}

// MBFile.Digest is the existing SHA-1 field. Decode only lossless encodings
// of that value; a different byte count does not identify another algorithm.
private func catalogueDigest(_ value: Any?) throws -> Data {
    let bytes: Data
    let form: CatalogueDigestError.Form
    if let raw = value as? Data {
        if raw.count == 20 { return raw }
        bytes = raw
        form = .binary
    } else if let text = value as? String {
        bytes = Data(text.utf8)
        form = .text
    } else {
        let kind: CatalogueDigestError.Form = value is NSNumber ? .number : value is NSNull ? .null : .unsupported
        throw CatalogueDigestError.malformed(kind, nil)
    }
    guard !bytes.isEmpty else { throw CatalogueDigestError.empty(form) }
    switch bytes.count {
    case 40:
        guard bytes.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { throw CatalogueDigestError.malformed(form, bytes.count) }
        var decoded = Data()
        for offset in stride(from: 0, to: 40, by: 2) {
            guard let byte = UInt8(String(decoding: bytes[offset..<offset+2], as: UTF8.self), radix: 16)
            else { throw CatalogueDigestError.malformed(form, bytes.count) }
            decoded.append(byte)
        }
        return decoded
    case 28:
        guard let decoded = Data(base64Encoded: bytes), decoded.count == 20,
              decoded.base64EncodedData() == bytes else { throw CatalogueDigestError.malformed(form, bytes.count) }
        return decoded
    default: throw CatalogueDigestError.length(form, bytes.count)
    }
}

@objc(BackupFileRecord)
final class FileRecord: NSObject, NSSecureCoding {
    @TaskLocal private static var readingCatalogue = false
    static var supportsSecureCoding: Bool { true }
    let size: Int64
    let encryption: Data?
    let digest: Data?
    let digestIssue: CatalogueDigestError?
    let protection: UInt32?
    let fileDate: Date?
    required init?(coder: NSCoder) {
        size = coder.decodeInt64(forKey: "Size")
        let timestamp = ["Birth", "LastModified"].lazy.filter { coder.containsValue(forKey: $0) }
            .map { coder.decodeInt64(forKey: $0) }.first { (1...32_503_680_000).contains($0) }
        fileDate = timestamp.map { Date(timeIntervalSince1970: Double($0)) }
        protection = coder.containsValue(forKey: "ProtectionClass")
            ? UInt32(exactly: coder.decodeInt64(forKey: "ProtectionClass")) : nil
        encryption = coder.decodeObject(of: NSData.self, forKey: "EncryptionKey") as Data?
        if !coder.containsValue(forKey: "Digest") {
            digest = nil
            digestIssue = .absent
        } else if Self.readingCatalogue {
            let value = coder.decodeObject(of: [NSData.self, NSString.self, NSNumber.self, NSNull.self], forKey: "Digest")
            do {
                digest = try catalogueDigest(value)
                digestIssue = nil
            } catch let issue as CatalogueDigestError {
                digest = nil
                digestIssue = issue
            } catch { return nil }
        } else {
            digest = coder.decodeObject(of: NSData.self, forKey: "Digest") as Data?
            digestIssue = nil
        }
    }
    func encode(with coder: NSCoder) { preconditionFailure("Read only") }

    static func parse(_ data: Data, catalogue: Bool = false) throws -> FileRecord {
        let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
        decoder.requiresSecureCoding = true
        decoder.decodingFailurePolicy = .setErrorAndReturn
        decoder.setClass(FileRecord.self, forClassName: "MBFile")
        defer { decoder.finishDecoding() }
        let decoded = $readingCatalogue.withValue(catalogue) {
            decoder.decodeObject(of: FileRecord.self, forKey: NSKeyedArchiveRootObjectKey)
        }
        guard let file = decoded,
              decoder.error == nil, file.size > 0, file.encryption?.count == 44 else { throw Problem.metadata }
        return file
    }
}

struct Backup {
    private let manifestFingerprint: String
    let root: URL
    let sourceScope: String
    let device: String
    let date: Date?
    let bag: Keybag
    let inventory: Inventory

    init(folder: URL, password: String) throws {
        root = try physicalFolder(folder)
        guard try root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true,
              let plist = try PropertyListSerialization.propertyList(from: readLocal(root.appendingPathComponent("Manifest.plist"), limit: 16 << 20),
                    format: nil) as? [String: Any], plist["IsEncrypted"] as? Bool == true,
              let keybag = plist["BackupKeyBag"] as? Data, let key = plist["ManifestKey"] as? Data
        else { throw Problem.format }
        device = (plist["Lockdown"] as? [String: Any])?["DeviceName"] as? String ?? "Unknown device"
        date = plist["Date"] as? Date
        for suffix in ["-wal", "-journal"] {
            var info = stat()
            let status = lstat(root.appendingPathComponent("Manifest.db" + suffix).path, &info)
            guard status == -1 && errno == ENOENT else { throw Problem.db }
        }
        bag = try Keybag(keybag, password: password)
        sourceScope = fingerprint(keybag) + fingerprint(key)
        let encrypted = try readLocal(root.appendingPathComponent("Manifest.db"))
        manifestFingerprint = fingerprint(encrypted)
        var db = try aes(encrypted, key: bag.key(key))
        inventory = try Self.scan(&db)
    }

    private static func scan(_ db: inout Data) throws -> Inventory {
        guard db.count >= 512, db.starts(with: Data("SQLite format 3\0".utf8)) else { throw Problem.db }
        let page = Int(db[16]) * 256 + Int(db[17])
        let length = Int(try db[28..<32].number()) * (page == 1 ? 65536 : page)
        guard length >= 512, (0...16).contains(db.count - length) else { throw Problem.db }
        // SQLite's in-memory VFS cannot open a WAL-mode header.
        db[18] = 1
        db[19] = 1
        return try db.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Inventory in
            var connection: OpaquePointer?
            let status = sqlite3_open(":memory:", &connection)
            defer { sqlite3_close(connection) }
            guard status == SQLITE_OK,
                  sqlite3_deserialize(connection, "main", buffer.bindMemory(to: UInt8.self).baseAddress,
                    Int64(length), Int64(length), UInt32(SQLITE_DESERIALIZE_READONLY)) == SQLITE_OK,
                  sqlite3_exec(connection, "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK
            else { throw Problem.db }
            let sql = """
            SELECT fileID,domain,relativePath,file FROM Files WHERE flags=1 AND (
              (domain IN ('CameraRollDomain','MediaDomain') AND
               (relativePath GLOB 'Media/DCIM/*' OR relativePath GLOB 'Media/PhotoData/Mutations/DCIM/*'))
              OR (domain IN ('CameraRollDomain','MediaDomain','HomeDomain') AND
                  lower(relativePath) IN ('media/photodata/photos.sqlite','media/photodata/photos.sqlite-wal',
                    'media/photodata/photos.sqlite-journal','photodata/photos.sqlite',
                    'photodata/photos.sqlite-wal','photodata/photos.sqlite-journal',
                    'library/photodata/photos.sqlite','library/photodata/photos.sqlite-wal',
                    'library/photodata/photos.sqlite-journal','media/photodata/photos.sqlite-shm',
                    'photodata/photos.sqlite-shm','library/photodata/photos.sqlite-shm')))
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(connection, sql, -1, &stmt, nil) == SQLITE_OK else { throw Problem.db }
            var inventory = Inventory()
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { return inventory }
                guard step == SQLITE_ROW, let id = sqlite3_column_text(stmt, 0),
                      let domain = sqlite3_column_text(stmt, 1), let path = sqlite3_column_text(stmt, 2),
                      (0...2).allSatisfy({ strlen(sqlite3_column_text(stmt, $0)) == sqlite3_column_bytes(stmt, $0) })
                else { throw Problem.db }
                let blob = sqlite3_column_blob(stmt, 3)
                let count = Int(sqlite3_column_bytes(stmt, 3))
                inventory.add(id: String(cString: id), domain: String(cString: domain), path: String(cString: path),
                              data: blob.map { Data(bytes: $0, count: count) } ?? Data())
            }
        }
    }
}

struct CatalogueLengthError: Error {
    let actual: Int64
    let expected: Int64
    var probe: CatalogueProbe?
    var recoverySnapshot: String?
    var schemaFailure: CatalogueError?

    var reason: CatalogueError { actual < expected ? .shorter : .longer }
    var summary: String {
        let difference = actual < expected ? "\(expected - actual) bytes shorter" : "\(actual - expected) bytes longer"
        return """
        \(reason.rawValue)
        Actual (encrypted Photos.sqlite): \(actual) bytes
        Expected (manifest): \(expected) bytes
        Difference: \(difference)
        """ + (probe.map { "\n" + $0.summary } ?? "") + (schemaFailure.map { "\n" + $0.rawValue } ?? "")
    }
}

enum CatalogueProbe {
    case failed(CatalogueError)
    case invalidHeader
    case layout(page: Int, declared: Int, available: Int, wal: Bool, result: Verdict)

    enum Verdict: String {
        case incomplete = "not run (page count mismatch or partial page)"
        case storage = "not run (private temporary copy unavailable; check local space)"
        case open = "not run (read-only SQLite setup failed)"
        case connection = "not run (immutable connection failed)"
        case readonly = "not run (read-only mode not confirmed)"
        case unsupported = "not run (SQLite could not prepare check)"
        case failed = "consistency errors reported"
        case interrupted = "could not complete"
        case ok = "ok (structure only, not authentication)"
    }

    var summary: String {
        let success = "Decryption: available blocks completed; unverified"
        switch self {
        case .failed(let error):
            return "Decryption: failed — \(error.rawValue)\nSQLite header and integrity_check: not run (decryption failed)"
        case .invalidHeader:
            return "\(success)\nSQLite header: invalid or incomplete\nintegrity_check: not run (invalid header)"
        case let .layout(page, declared, available, wal, result):
            return """
            \(success)
            SQLite header: recognized\(wal ? " (WAL mode; main file only, unverified and possibly stale)" : "")
            Page size: \(page) bytes
            Declared pages: \(declared)
            Available full pages: \(available)
            integrity_check: \(result.rawValue)
            """
        }
    }

    static func inspect(_ data: inout Data, outside backup: URL,
                        checkedWAL: (OpaquePointer?) throws -> Void = { _ in }) throws -> Self {
        try Task.checkCancellation()
        guard data.count >= 100, data.starts(with: Data("SQLite format 3\0".utf8)),
              [1, 2].contains(data[18]), data[18] == data[19] else { return .invalidHeader }
        let encoded = Int(data[16]) * 256 + Int(data[17])
        let page = encoded == 1 ? 65536 : encoded
        guard page >= 512, page.nonzeroBitCount == 1 else { return .invalidHeader }
        let declared = Int(try data[28..<32].number())
        let available = data.count / page
        let wal = data[18] == 2
        func report(_ result: Verdict) -> Self {
            .layout(page: page, declared: declared, available: available, wal: wal, result: result)
        }
        let extra = data.count % page
        guard declared > 0, declared == available,
              extra == 0 || (extra == 16 && data.suffix(16).allSatisfy({ $0 == 16 })) else {
            return report(.incomplete)
        }
        if wal {
            do { return report(try immutableCheck(data.prefix(available * page), outside: backup, checkedWAL: checkedWAL)) }
            catch is CancellationError { throw CancellationError() }
            catch let error as CatalogueError { throw error }
            catch let error as HiddenError { throw error }
            catch { return report(.storage) }
        }
        return try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            let size = Int64(available * page)
            guard sqlite3_open(":memory:", &db) == SQLITE_OK,
                  sqlite3_deserialize(db, "main", buffer.bindMemory(to: UInt8.self).baseAddress,
                                      size, size, UInt32(SQLITE_DESERIALIZE_READONLY)) == SQLITE_OK else { return report(.open) }
            return report(try checkDatabase(db))
        }
    }

    private static func immutableCheck(_ bytes: Data, outside backup: URL,
                                       checkedWAL: (OpaquePointer?) throws -> Void) throws -> Verdict {
        let fm = FileManager.default
        let base = try physicalFolder(fm.temporaryDirectory)
        var relation = FileManager.URLRelationship.other
        try fm.getRelationship(&relation, ofDirectoryAt: backup, toItemAt: base)
        guard relation == .other, try base.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { return .storage }
        var folder = base.appendingPathComponent("CatalogueProbe-" + UUID().uuidString, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { return .storage }
        defer { rmdir(folder.path) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let file = folder.appendingPathComponent("main.sqlite")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { return .storage }
        defer { unlink(file.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        for start in stride(from: 0, to: bytes.count, by: 1 << 20) {
            try Task.checkCancellation()
            try handle.write(contentsOf: bytes[start..<min(start + (1 << 20), bytes.count)])
        }
        try handle.close()
        try Task.checkCancellation()
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let uri = file.absoluteString + "?mode=ro&immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_URI | SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK
        else { return .connection }
        guard sqlite3_db_readonly(db, "main") == 1 else { return .readonly }
        let verdict = try checkDatabase(db)
        if verdict == .ok {
            try Task.checkCancellation()
            try checkedWAL(db)
        }
        return verdict
    }

    private static func checkDatabase(_ db: OpaquePointer?) throws -> Verdict {
        guard sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON",
                           nil, nil, nil) == SQLITE_OK else { return .open }
        sqlite3_progress_handler(db, 10000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        var check: OpaquePointer?
        defer { sqlite3_finalize(check) }
        guard sqlite3_prepare_v2(db, "PRAGMA integrity_check(1)", -1, &check, nil) == SQLITE_OK else {
            try Task.checkCancellation()
            return .unsupported
        }
        let step = sqlite3_step(check)
        try Task.checkCancellation()
        guard step == SQLITE_ROW, let text = sqlite3_column_text(check, 0) else { return .interrupted }
        guard sqlite3_column_bytes(check, 0) == 2, text[0] == 111, text[1] == 107 else { return .failed }
        let done = sqlite3_step(check)
        try Task.checkCancellation()
        return done == SQLITE_DONE ? .ok : .interrupted
    }
}

enum CatalogueError: String, Error, CaseIterable {
    case missing = "CAT01: No supported Photos catalogue in the manifest. Try a complete local backup."
    case multiple = "CAT02: Multiple catalogues. Use one intact backup without merging copies."
    case wal = "CAT03: A write-ahead log may contain newer flags. Use a finished standalone backup. Do not delete sidecars."
    case journal = "CAT04: A rollback journal is present. Use a clean backup. Do not delete sidecars."
    case sharedMemory = "CAT04S: A shared-memory sidecar prevents recovery. Use a clean backup."
    case identifier = "CAT05: Catalogue identifier mismatch. Recopy the entire backup."
    case record = "CAT06: Unsupported catalogue file record or encryption metadata. Try a new encrypted backup."
    case size = "CAT08: Catalogue exceeds the 1 GiB memory limit. This size is unsupported."
    case inaccessible = "CAT09: Catalogue missing or inaccessible. Check the local copy and permissions."
    case key = "CAT10: Cannot unlock the catalogue protection class. Try a new encrypted backup."
    case stat = "CAT11F: Cannot inspect catalogue file. Check local access."
    case shape = "CAT11N: Catalogue is not a regular file. Use an intact local backup."
    case empty = "CAT11E: Empty catalogue file. Recopy the entire backup."
    case alignment = "CAT11A: Encrypted length is not block-aligned. Check the complete backup copy."
    case shorter = "CAT11S: Encrypted file shorter than manifest size. Recopy the entire backup."
    case longer = "CAT11L: Encrypted file exceeds manifest size by more than one block. Check backup consistency."
    case setup = "CAT11C: Cannot initialize catalogue decryption. Share this code."
    case read = "CAT11R: Catalogue read failed. Check local storage and permissions."
    case eof = "CAT11T: Catalogue ended during reading. Use a finished local copy."
    case update = "CAT11U: Catalogue decryption update failed. Share this code."
    case final = "CAT11B: Catalogue decryption did not finish cleanly. Check backup consistency."
    case output = "CAT11O: Decrypted length mismatch. Check backup consistency."
    case header = "CAT12: Invalid or incomplete SQLite header. Use a complete backup."
    case pages = "CAT12P: SQLite page layout disagrees with catalogue length. Use a complete backup."
    case table = "CAT13: No supported asset table. Share this code to request layout support."
    case conflict = "CAT14: Multiple asset tables. Hidden flags cannot be attributed safely."
    case hidden = "CAT15: No supported hidden flag column. Hidden status is unknown."
    case mapping = "CAT16: Missing asset directory or filename columns. Cannot map flags safely."
    case sqlite = "CAT17: SQLite could not read the catalogue safely. Check the backup copy."
    case database = "CAT17D: Cannot open the read-only SQLite catalogue. Check available memory and backup."
    case consistency = "CAT17I: SQLite consistency check failed. Use a fresh standalone backup."
    case flags = "CAT18: No usable hidden flags. Unknown values are not treated as visible."
}

struct Favourites {
    var hiddenRows = 0
    var unknownRows = 0
    var separateMovies = Set<String>()
    var flags = [String: Bool]()
    var listed = Set<String>()
    var status = "No Photos.sqlite in this backup. Favourites unknown."

    func flag(_ files: [Media]) -> Bool? {
        guard let first = files.first, files.dropFirst().allSatisfy({ !listed.contains($0.id) }) else { return nil }
        return flags[first.id]
    }

    static func read(_ data: inout Data, inventory: Inventory, hiddenOnly: Bool = false,
                     checkIntegrity: Bool = false) throws -> Favourites {
        guard data.count >= 512, data.starts(with: Data("SQLite format 3\0".utf8)),
              [1, 2].contains(data[18]), data[18] == data[19] else { throw CatalogueError.header }
        let page = Int(data[16]) * 256 + Int(data[17])
        guard Int(try data[28..<32].number()) * (page == 1 ? 65536 : page) == data.count else { throw CatalogueError.pages }
        data[18] = 1
        data[19] = 1
        return try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            let size = Int64(buffer.count)
            guard sqlite3_open(":memory:", &db) == SQLITE_OK,
                  sqlite3_deserialize(db, "main", buffer.bindMemory(to: UInt8.self).baseAddress,
                                      size, size, UInt32(SQLITE_DESERIALIZE_READONLY)) == SQLITE_OK,
                  sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON",
                               nil, nil, nil) == SQLITE_OK else { throw CatalogueError.database }
            if checkIntegrity {
                sqlite3_progress_handler(db, 10000, { _ in Task.isCancelled ? 1 : 0 }, nil)
                var check: OpaquePointer?
                defer { sqlite3_finalize(check) }
                guard sqlite3_prepare_v2(db, "PRAGMA integrity_check", -1, &check, nil) == SQLITE_OK,
                      sqlite3_step(check) == SQLITE_ROW, let verdict = sqlite3_column_text(check, 0),
                      String(cString: verdict) == "ok", sqlite3_step(check) == SQLITE_DONE else {
                    try Task.checkCancellation()
                    throw CatalogueError.consistency
                }
            }
            return try readRows(db, inventory: inventory, hiddenOnly: hiddenOnly)
        }
    }

    static func readRows(_ db: OpaquePointer?, inventory: Inventory, hiddenOnly: Bool,
                         schemaOnly: Bool = false) throws -> Favourites {
            var schema: OpaquePointer?
            defer { sqlite3_finalize(schema) }
            let query = "SELECT upper(name) FROM pragma_table_list WHERE schema='main' AND type='table' AND upper(name) IN ('ZASSET','ZGENERICASSET')"
            guard sqlite3_prepare_v2(db, query, -1, &schema, nil) == SQLITE_OK else { throw CatalogueError.sqlite }
            let step = sqlite3_step(schema)
            if step == SQLITE_DONE { throw CatalogueError.table }
            guard step == SQLITE_ROW, let name = sqlite3_column_text(schema, 0) else { throw CatalogueError.sqlite }
            let table = String(cString: name)
            guard ["ZASSET", "ZGENERICASSET"].contains(table) else { throw CatalogueError.table }
            switch sqlite3_step(schema) {
            case SQLITE_DONE: break
            case SQLITE_ROW: throw CatalogueError.conflict
            default: throw CatalogueError.sqlite
            }
            if hiddenOnly {
                var columns: OpaquePointer?
                defer { sqlite3_finalize(columns) }
                guard sqlite3_prepare_v2(db, "SELECT * FROM \(table) LIMIT 0", -1, &columns, nil) == SQLITE_OK
                else { throw CatalogueError.sqlite }
                let names = (0..<sqlite3_column_count(columns)).map { String(cString: sqlite3_column_name(columns, $0)).uppercased() }
                guard names.contains("ZHIDDEN") else { throw CatalogueError.hidden }
                guard names.contains("ZDIRECTORY"), names.contains("ZFILENAME") else { throw CatalogueError.mapping }
            }
            if schemaOnly { return Favourites() }
            var rows: OpaquePointer?
            defer { sqlite3_finalize(rows) }
            let sql = hiddenOnly ? """
                WITH assets AS (
                    SELECT rtrim(CASE WHEN ZDIRECTORY GLOB 'DCIM/*' THEN 'Media/' || ZDIRECTORY
                                     WHEN ZDIRECTORY GLOB '/var/mobile/Media/DCIM/*' THEN substr(ZDIRECTORY,13)
                                     WHEN ZDIRECTORY GLOB '/private/var/mobile/Media/DCIM/*' THEN substr(ZDIRECTORY,21)
                                     ELSE ZDIRECTORY END, '/') AS directory, ZFILENAME AS filename, ZHIDDEN AS hidden
                    FROM \(table)
                ), counted AS (
                    SELECT directory, filename, hidden,
                           count(*) OVER (PARTITION BY directory, filename) AS copies,
                           max(CASE WHEN lower(substr(filename,-4)) IN ('.mov','.mp4','.m4v') THEN 1 ELSE 0 END)
                               OVER (PARTITION BY directory, upper(substr(filename,1,instr(filename,'.')))) AS movieListed,
                           sum(CASE WHEN typeof(hidden)='integer' AND hidden IN (0,1) THEN 0 ELSE 1 END) OVER () AS unknowns
                    FROM assets
                )
                SELECT directory, filename, hidden, copies, unknowns, movieListed FROM counted
                WHERE typeof(hidden)='integer' AND hidden=1
                UNION ALL SELECT NULL,NULL,NULL,count(*),coalesce(max(unknowns),0),0 FROM counted
                """ : "SELECT ZDIRECTORY,ZFILENAME,ZFAVORITE FROM \(table)"
            guard sqlite3_prepare_v2(db, sql, -1, &rows, nil) == SQLITE_OK else { throw CatalogueError.sqlite }
            if hiddenOnly {
                sqlite3_progress_handler(db, 10000, { _ in Task.isCancelled ? 1 : 0 }, nil)
            }
            func text(_ column: Int32) -> String? {
                guard sqlite3_column_type(rows, column) == SQLITE_TEXT,
                      let value = sqlite3_column_text(rows, column),
                      strlen(value) == sqlite3_column_bytes(rows, column) else { return nil }
                return String(bytes: UnsafeBufferPointer(start: value, count: strlen(value)), encoding: .utf8)
            }
            var result = Favourites(status: "Backup favourites checked")
            while true {
                try Task.checkCancellation()
                let step = sqlite3_step(rows)
                if step == SQLITE_INTERRUPT { throw CancellationError() }
                if step == SQLITE_DONE { return result }
                guard step == SQLITE_ROW else { throw CatalogueError.sqlite }
                if hiddenOnly {
                    result.unknownRows = Int(sqlite3_column_int64(rows, 4))
                    if sqlite3_column_type(rows, 2) == SQLITE_NULL {
                        if result.unknownRows > 0 && result.unknownRows == sqlite3_column_int64(rows, 3) {
                            throw CatalogueError.flags
                        }
                        continue
                    }
                    result.hiddenRows += 1
                    guard sqlite3_column_int64(rows, 3) == 1 else { continue }
                }
                guard let directory = text(0), let filename = text(1), !filename.contains("/") else { continue }
                let path = directory.hasPrefix("DCIM/") ? "Media/" + directory : directory
                guard path.hasPrefix("Media/DCIM/"), let ids = inventory.originalIDs[path + "/" + filename],
                      ids.count == 1, let id = ids.first else { continue }
                let flag = sqlite3_column_int64(rows, 2)
                if hiddenOnly && sqlite3_column_int(rows, 5) != 0 { result.separateMovies.insert(id) }
                guard result.listed.insert(id).inserted, sqlite3_column_type(rows, 2) == SQLITE_INTEGER,
                      flag == 0 || flag == 1 else { result.flags[id] = nil; continue }
                result.flags[id] = flag == 1
            }
    }
}

extension Backup {
    func hiddenSuggestions(diagnoseShort: Bool = false, recovery: String? = nil) throws -> (flags: Favourites, snapshot: String) {
        let file = try inventory.hiddenCatalogue(suggestions: true)
        for suffix in ["-wal", "-journal"] {
            var info = stat()
            guard lstat(root.appendingPathComponent("Manifest.db" + suffix).path, &info) == -1,
                  errno == ENOENT else { throw HiddenError.changed }
        }
        guard try fingerprint(readLocal(root.appendingPathComponent("Manifest.db"))) == manifestFingerprint else {
            throw HiddenError.changed
        }
        var data = Data()
        var recovered: Favourites?
        let snapshot: String
        do {
            snapshot = try decryptStream(file, mode: .suggestions, diagnoseShort: diagnoseShort || recovery != nil,
                                         recovery: recovery, recovered: { recovered = $0 }) { data.append($0) }
        } catch let mismatch as CatalogueLengthError {
            guard let recovery else { throw mismatch }
            guard mismatch.recoverySnapshot == recovery, let recovered else { throw HiddenError.changed }
            try Task.checkCancellation()
            return (recovered, recovery)
        }
        guard recovery == nil else { throw HiddenError.changed }
        let flags = try Favourites.read(&data, inventory: inventory, hiddenOnly: true, checkIntegrity: true)
        return (flags, snapshot)
    }

    func hiddenFlags(diagnoseShort: Bool = false) throws -> Favourites {
        let file = try inventory.hiddenCatalogue()
        var data = Data()
        _ = try decryptStream(file, mode: .catalogue, diagnoseShort: diagnoseShort) { data.append($0) }
        return try Favourites.read(&data, inventory: inventory, hiddenOnly: true)
    }

    func favourites() throws -> Favourites {
        guard !inventory.catalogues.isEmpty else { return Favourites() }
        guard inventory.originalCatalogueLocation, inventory.catalogues.count == 1, let file = inventory.catalogues.first,
              file.name == "Photos.sqlite" else {
            return Favourites(status: "Incomplete or ambiguous Photos database. Favourites unknown.")
        }
        if let issue = file.record?.digestIssue { return Favourites(status: issue.message + " Favourites unknown.") }
        guard file.record?.digest?.count == 20 else { return Favourites(status: "Invalid catalogue record. Favourites unknown.") }
        do {
            var data = try bytes(file)
            return try Favourites.read(&data, inventory: inventory)
        } catch is CancellationError { throw CancellationError() }
        catch { return Favourites(status: "Unsupported, oversized or unreadable Photos database. Favourites unknown.") }
    }
}
