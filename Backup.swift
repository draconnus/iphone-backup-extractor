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

@objc(BackupFileRecord)
final class FileRecord: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let size: Int64
    let encryption: Data?
    let digest: Data?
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
        digest = coder.containsValue(forKey: "Digest") ? coder.decodeObject(of: NSData.self, forKey: "Digest") as Data? : nil
    }
    func encode(with coder: NSCoder) { preconditionFailure("Read only") }

    static func parse(_ data: Data) throws -> FileRecord {
        let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
        decoder.requiresSecureCoding = true
        decoder.decodingFailurePolicy = .setErrorAndReturn
        decoder.setClass(FileRecord.self, forClassName: "MBFile")
        defer { decoder.finishDecoding() }
        guard let file = decoder.decodeObject(of: FileRecord.self, forKey: NSKeyedArchiveRootObjectKey),
              decoder.error == nil, file.size > 0, file.encryption?.count == 44 else { throw Problem.metadata }
        return file
    }
}

struct Backup {
    let root: URL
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
        var db = try aes(readLocal(root.appendingPathComponent("Manifest.db")), key: bag.key(key))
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
            SELECT fileID,domain,relativePath,file FROM Files WHERE flags=1
            AND domain IN ('CameraRollDomain','MediaDomain')
            AND (relativePath GLOB 'Media/DCIM/*' OR relativePath GLOB 'Media/PhotoData/Mutations/DCIM/*')
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(connection, sql, -1, &stmt, nil) == SQLITE_OK else { throw Problem.db }
            var inventory = Inventory()
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { return inventory }
                guard step == SQLITE_ROW, let id = sqlite3_column_text(stmt, 0),
                      let domain = sqlite3_column_text(stmt, 1), let path = sqlite3_column_text(stmt, 2)
                else { throw Problem.db }
                let blob = sqlite3_column_blob(stmt, 3)
                let count = Int(sqlite3_column_bytes(stmt, 3))
                inventory.add(id: String(cString: id), domain: String(cString: domain), path: String(cString: path),
                              data: blob.map { Data(bytes: $0, count: count) } ?? Data())
            }
        }
    }
}
