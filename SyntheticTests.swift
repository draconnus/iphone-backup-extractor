import Foundation
import CommonCrypto
import SQLite3

final class FixtureRecord: NSObject, NSCoding {
    let bytes: Data
    let key: Data
    init(_ bytes: Data, _ key: Data) { self.bytes = bytes; self.key = key }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        coder.encode(Int64(bytes.count), forKey: "Size")
        coder.encode(4, forKey: "ProtectionClass")
        coder.encode(key as NSData, forKey: "EncryptionKey")
        coder.encode(sha1(bytes) as NSData, forKey: "Digest")
    }
    func archive() -> Data {
        let encoder = NSKeyedArchiver(requiringSecureCoding: false)
        encoder.setClassName("MBFile", for: FixtureRecord.self)
        encoder.encode(self, forKey: NSKeyedArchiveRootObjectKey)
        encoder.finishEncoding()
        return encoder.encodedData
    }
}

func wrap(_ key: Data, _ secret: Data) -> Data {
    var bytes = [UInt8](repeating: 0, count: 40)
    var n = 40
    let code = CCSymmetricKeyWrap(CCWrappingAlgorithm(kCCWRAPAES), CCrfc3394_iv, CCrfc3394_ivLen,
                                   Array(secret), 32, Array(key), 32, &bytes, &n)
    precondition(code == kCCSuccess)
    return Data(bytes)
}

func field(_ name: String, _ bytes: Data) -> Data {
    Data(name.utf8) + Data([0,0,0,UInt8(bytes.count)]) + bytes
}

@main
struct Tests {
    static func main() async throws {
        let fm = FileManager.default
        guard CommandLine.arguments.count == 2 else { throw Problem.destination }
        let runner = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let tmp = try physicalFolder(runner).appendingPathComponent(UUID().uuidString)
        let root = tmp.appendingPathComponent("copy")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let password = UUID().uuidString
        let salt = Data(repeating: 3, count: 20)
        let first = try derive(Data(password.utf8), salt: salt, rounds: 10, prf: kCCPRFHmacAlgSHA256)
        let secret = try derive(first, salt: salt, rounds: 10, prf: kCCPRFHmacAlgSHA1)
        let classKey = Data(repeating: 7, count: 32)
        let fileKey = Data(repeating: 11, count: 32)
        let prefixed = Data([4,0,0,0]) + wrap(fileKey, classKey)
        let uuid = field("UUID", Data(repeating: 0, count: 16))
        let rounds = Data([0,0,0,10])
        let bag = [uuid, field("DPSL", salt), field("DPIC", rounds), field("SALT", salt),
                   field("ITER", rounds), uuid, field("CLAS", Data([0,0,0,4])),
                   field("WRAP", Data([0,0,0,2])), field("WPKY", wrap(classKey, secret))].reduce(Data(), +)
        let plist: [String: Any] = ["BackupKeyBag": bag, "ManifestKey": prefixed, "IsEncrypted": true,
                                   "Lockdown": ["DeviceName": "Synthetic"], "Date": Date()]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            .write(to: root.appendingPathComponent("Manifest.plist"))
        var db: OpaquePointer?
        let path = tmp.appendingPathComponent("fixture.sqlite")
        precondition(sqlite3_open(path.path, &db) == SQLITE_OK)
        func sql(_ text: String) {
            precondition(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK)
        }
        sql("CREATE TABLE Files(fileID TEXT, domain TEXT, relativePath TEXT, flags INT, file BLOB)")
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let dcim = "Media/DCIM/100APPLE/"
        let render = "Media/PhotoData/Mutations/DCIM/100APPLE/IMG_0004/Adjustments/FullSizeRender.JPG"
        var expected = [String: Data]()
        for name in ["IMG_0001.PNG","IMG_0002.MOV","IMG_0003.HEIC","IMG_0003.MOV","IMG_0004.JPG",
                     "IMG_0004.AAE","IMG_0005.JPG","IMG_0005.AAE",render,"unrelated.JPG","unknown.xyz"] {
            let relative = name == render ? name : dcim + name
            let domain = name == "unrelated.JPG" ? "AppDomain-test" : "CameraRollDomain"
            let id = identifier(domain, relative)
            let bytes = name.hasSuffix(".PNG") ? png :
                name == "IMG_0002.MOV" ? Data(repeating: 37, count: (2 << 20) + 9) : Data(name.utf8)
            let record = FixtureRecord(bytes, prefixed).archive().map { String(format: "%02x", $0) }.joined()
            sql("INSERT INTO Files VALUES ('\(id)','\(domain)','\(relative)',1,X'\(record)')")
            let location = root.appendingPathComponent(String(id.prefix(2)))
            try fm.createDirectory(at: location, withIntermediateDirectories: true)
            let pad = 16 - bytes.count % 16
            try aes(bytes + Data(repeating: UInt8(pad), count: pad), key: fileKey, operation: kCCEncrypt)
                .write(to: location.appendingPathComponent(id))
            expected[(name as NSString).lastPathComponent] = bytes
        }
        sqlite3_close(db)
        let manifest = root.appendingPathComponent("Manifest.db")
        let encrypted = try aes(Data(contentsOf: path) + Data(repeating: 16, count: 16), key: fileKey, operation: kCCEncrypt)
        try encrypted.write(to: manifest)
        do { _ = try Backup(folder: root, password: "incorrect"); fatalError() } catch Problem.unlock {}
        let backup = try Backup(folder: root, password: password)
        let summary = Summary(backup.inventory)
        precondition(summary.items.count == 5 && summary.sample.count == 4 && summary.missing.count == 1)
        precondition(backup.inventory.skipped == 1 && backup.device == "Synthetic")
        let image = try backup.thumbnail(summary.items[0].originals[0])
        precondition(image.width == 1)
        let alias = tmp.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        for folder in [root, alias, root.appendingPathComponent(String(summary.items[0].files[0].id.prefix(2)))] {
            do { _ = try backup.export(summary, to: folder); fatalError() } catch Problem.destination {}
        }
        let sample = try backup.export(summary, to: tmp)
        precondition(sample.verified == 6 && sample.failed == 0)
        let report = try String(contentsOf: sample.url.appendingPathComponent("Report.txt"), encoding: .utf8)
        precondition(report.contains("IMG_0005") && report.contains("SHA-1 matched"))
        let files = try fm.subpathsOfDirectory(atPath: sample.url.path)
        let pair = files.filter { $0.contains("IMG_0003") }
        precondition(pair.count == 2 && Set(pair.map { ($0 as NSString).deletingLastPathComponent }).count == 1)
        precondition(files.contains("Edits/1/FullSizeRender.JPG") && !files.contains(where: { $0.hasSuffix("AAE") }))
        for name in files where expected[(name as NSString).lastPathComponent] != nil {
            let bytes = try readLocal(sample.url.appendingPathComponent(name))
            precondition(bytes == expected[(name as NSString).lastPathComponent])
        }
        let unchanged = try readLocal(manifest)
        precondition(encrypted == unchanged)
        let streamed = tmp.appendingPathComponent("multi-chunk.mov")
        _ = try backup.stream(summary.items[1].originals[0], to: streamed)
        let streamedBytes = try readLocal(streamed)
        precondition(streamedBytes == expected["IMG_0002.MOV"])
        try await syncTests(backup: backup, summary: summary, parent: tmp, png: png)
        let id = summary.items[0].files[0].id
        let target = root.appendingPathComponent(String(id.prefix(2))).appendingPathComponent(id)
        var damaged = try readLocal(target)
        damaged[0] ^= 1
        try damaged.write(to: target)
        let partial = try backup.export(summary, to: tmp)
        precondition(partial.url != sample.url && partial.failed == 1 && partial.verified == 5)
        try Data([1]).write(to: root.appendingPathComponent("Manifest.db-wal"))
        do { _ = try Backup(folder: root, password: password); fatalError() } catch Problem.db {}
        print("PASS: encrypted fixture, password rejection, scope, preview, sample, pairing, edits, safe destinations, readback and corruption")
    }
}
