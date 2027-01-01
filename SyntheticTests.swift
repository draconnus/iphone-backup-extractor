import Foundation
import CommonCrypto
import SQLite3

final class FixtureRecord: NSObject, NSCoding {
    let bytes: Data
    let key: Data
    var digest: NSObject?
    init(_ bytes: Data, _ key: Data) { self.bytes = bytes; self.key = key; digest = sha1(bytes) as NSData }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        coder.encode(Int64(bytes.count), forKey: "Size")
        coder.encode(4, forKey: "ProtectionClass")
        coder.encode(key as NSData, forKey: "EncryptionKey")
        if let digest { coder.encode(digest, forKey: "Digest") }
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
        var catalogue: OpaquePointer?
        let cataloguePath = tmp.appendingPathComponent("catalogue.sqlite")
        precondition(sqlite3_open(cataloguePath.path, &catalogue) == SQLITE_OK)
        precondition(sqlite3_exec(catalogue, """
            CREATE TABLE ZASSET(ZDIRECTORY TEXT,ZFILENAME TEXT,ZFAVORITE INTEGER);
            INSERT INTO ZASSET VALUES ('DCIM/100APPLE','IMG_0001.PNG',1),
              ('DCIM/101APPLE','IMG_0001.PNG',0),('Media/DCIM/100APPLE','IMG_0002.MOV',0),
              ('DCIM/100APPLE','IMG_0003.HEIC',1),('DCIM/100APPLE','IMG_0005.JPG',0),
              ('DCIM/100APPLE','IMG_0004.JPG',NULL),('DCIM/100APPLE','IMG_0005.JPG',1);
            ALTER TABLE ZASSET ADD COLUMN ZHIDDEN INTEGER;
            UPDATE ZASSET SET ZHIDDEN=1 WHERE ZFILENAME IN ('IMG_0001.PNG','IMG_0003.HEIC','IMG_0004.JPG','IMG_0005.JPG')
                AND ZDIRECTORY='DCIM/100APPLE';
            UPDATE ZASSET SET ZHIDDEN=0 WHERE ZFILENAME='IMG_0002.MOV';
            INSERT INTO ZASSET VALUES ('DCIM/100APPLE','IMG_0006.JPG',NULL,1);
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(catalogue)
        let catalogueData = try Data(contentsOf: cataloguePath)
        let catalogueName = "Media/PhotoData/Photos.sqlite"
        sql("CREATE TABLE Files(fileID TEXT, domain TEXT, relativePath TEXT, flags INT, file BLOB)")
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let dcim = "Media/DCIM/100APPLE/"
        let render = "Media/PhotoData/Mutations/DCIM/100APPLE/IMG_0004/Adjustments/FullSizeRender.JPG"
        var expected = [String: Data]()
        for name in ["IMG_0001.PNG","IMG_0002.MOV","IMG_0003.HEIC","IMG_0003.MOV","IMG_0004.JPG",
                     "IMG_0004.AAE","IMG_0005.JPG","IMG_0005.AAE",render,"unrelated.JPG","unknown.xyz",catalogueName] {
            let relative = name == render || name == catalogueName ? name : dcim + name
            let domain = name == "unrelated.JPG" ? "AppDomain-test" : "CameraRollDomain"
            let id = identifier(domain, relative)
            let bytes = name == catalogueName ? catalogueData : name.hasSuffix(".PNG") ? png :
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
        let flags = try backup.favourites()
        let hidden = try backup.hiddenFlags()
        precondition(hidden.hiddenRows == 6 && hidden.flags.count == 3 && hidden.unknownRows == 1)
        precondition(flags.flags.count == 3 && flags.flag(summary.items[0].originals) == true)
        precondition(flags.flag(summary.items[1].originals) == false)
        precondition(flags.flag(summary.items[3].originals) == nil && flags.flag(summary.items[4].originals) == nil)
        var unsupported = try Data(contentsOf: path)
        do { _ = try Favourites.read(&unsupported, inventory: backup.inventory, hiddenOnly: true); fatalError() }
        catch CatalogueError.table {}
        do { _ = try Favourites.read(&unsupported, inventory: backup.inventory); fatalError() } catch CatalogueError.table {}
        var ambiguous = backup.inventory
        ambiguous.originalIDs[dcim + "IMG_0001.PNG"]?.append("other-domain")
        var metadata = catalogueData
        let checked = try Favourites.read(&metadata, inventory: ambiguous)
        precondition(checked.flag(summary.items[0].originals) == nil)
        precondition(sqlite3_open(cataloguePath.path, &catalogue) == SQLITE_OK)
        precondition(sqlite3_exec(catalogue, "ALTER TABLE ZASSET RENAME TO ZGENERICASSET", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(catalogue)
        var legacy = try Data(contentsOf: cataloguePath)
        let earlier = try Favourites.read(&legacy, inventory: backup.inventory)
        precondition(earlier.flags == flags.flags)
        func expect(_ failure: CatalogueError, _ action: () throws -> Void) throws {
            do { try action(); fatalError("Expected \(failure)") }
            catch let error as CatalogueError { precondition(error == failure) }
        }
        try expect(.missing) { _ = try Inventory().hiddenCatalogue() }
        for (suffix, failure) in [("-wal", CatalogueError.wal), ("-journal", .journal), ("", .multiple)] {
            var test = backup.inventory
            let relative = catalogueName + suffix
            test.add(id: identifier("CameraRollDomain", relative), domain: "CameraRollDomain", path: relative, data: Data())
            if suffix == "-wal" { precondition(test.walDiagnostic.hasSuffix(": listed")) }
            try expect(failure) { _ = try test.hiddenCatalogue() }
        }
        let reference = try backup.inventory.hiddenCatalogue()
        let expectedDigest = sha1(catalogueData)
        let hex = expectedDigest.map { String(format: "%02X", $0) }.joined()
        let base64 = expectedDigest.base64EncodedString()
        func digestFixture(_ value: NSObject?) -> Inventory {
            let fixture = FixtureRecord(catalogueData, prefixed)
            fixture.digest = value
            var inventory = Inventory()
            inventory.add(id: reference.id, domain: "CameraRollDomain", path: catalogueName, data: fixture.archive())
            return inventory
        }
        for value: NSObject in [expectedDigest as NSData, hex as NSString, Data(hex.lowercased().utf8) as NSData,
                                base64 as NSString, Data(base64.utf8) as NSData] {
            let file = try digestFixture(value).hiddenCatalogue()
            var decoded = Data()
            _ = try backup.decryptStream(file, mode: .catalogue) { decoded.append($0) }
            precondition(decoded == catalogueData && file.record?.digest == expectedDigest)
        }
        let invalid: [(NSObject?, CatalogueDigestError)] = [
            (nil, .absent), (NSData(), .empty(.binary)), ("" as NSString, .empty(.text)),
            (NSNumber(value: 12), .malformed(.number, nil)), (NSNull(), .malformed(.null, nil)),
            (Data(repeating: 1, count: 32) as NSData, .length(.binary, 32)),
            (String(repeating: "!", count: 40) as NSString, .malformed(.text, 40)),
            (Data(repeating: 33, count: 28) as NSData, .malformed(.binary, 28)),
            ("PRIVATE_SENTINEL" as NSString, .length(.text, 16))
        ]
        for (value, issue) in invalid {
            if value != nil {
                do { _ = try digestFixture(value).hiddenCatalogue(suggestions: true); fatalError() }
                catch let actual as CatalogueDigestError { precondition(actual == issue) }
            }
            do { _ = try digestFixture(value).hiddenCatalogue(); fatalError() }
            catch let actual as CatalogueDigestError {
                precondition(actual == issue && !HiddenError.message(actual).contains("PRIVATE_SENTINEL"))
                precondition(actual.summary.contains("Stage: manifest digest parsing") &&
                             actual.summary.contains("no WAL or journal listed") &&
                             !actual.summary.contains("PRIVATE_SENTINEL") && !actual.summary.contains(hex))
            }
        }
        let wrong = try digestFixture(String(repeating: "0", count: 40) as NSString).hiddenCatalogue()
        do { _ = try backup.decryptStream(wrong, mode: .catalogue) { _ in }; fatalError() }
        catch CatalogueDigestError.mismatch {}
        print("PASS: encrypted catalogue with 5 SHA-1 representations, 9 invalid or missing fields, mismatch and safe diagnostics")
        let actual = root.appendingPathComponent(String(reference.id.prefix(2))).appendingPathComponent(reference.id)
        var payload = try readLocal(actual)
        payload[0] ^= 1
        try payload.write(to: actual)
        do { _ = try backup.hiddenFlags(); fatalError() } catch CatalogueDigestError.mismatch {}
        payload[0] ^= 1
        try payload.write(to: actual)
        func variant(_ sql: String) throws -> Favourites {
            var handle: OpaquePointer?
            precondition(sqlite3_open(cataloguePath.path, &handle) == SQLITE_OK)
            precondition(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(handle)
            var data = try Data(contentsOf: cataloguePath)
            return try Favourites.read(&data, inventory: backup.inventory, hiddenOnly: true)
        }
        let absolute = try variant("""
            UPDATE ZGENERICASSET SET ZDIRECTORY='/private/var/mobile/Media/DCIM/100APPLE/' WHERE ZFILENAME='IMG_0003.HEIC';
            UPDATE ZGENERICASSET SET ZDIRECTORY='/var/mobile/Media/DCIM/100APPLE' WHERE ZFILENAME='IMG_0004.JPG';
            """)
        precondition(absolute.flags == hidden.flags)
        try expect(.flags) { _ = try variant("UPDATE ZGENERICASSET SET ZHIDDEN=NULL") }
        try expect(.conflict) { _ = try variant("CREATE TABLE ZASSET(ZHIDDEN INTEGER)") }
        try expect(.mapping) { _ = try variant("DROP TABLE ZGENERICASSET") }
        try expect(.hidden) { _ = try variant("ALTER TABLE ZASSET RENAME COLUMN ZHIDDEN TO OTHER") }
        let alt = "PhotoData/PHOTOS.sqlite"
        let altID = identifier("HomeDomain", alt)
        let altDir = root.appendingPathComponent(String(altID.prefix(2)))
        try fm.createDirectory(at: altDir, withIntermediateDirectories: true)
        try payload.write(to: altDir.appendingPathComponent(altID))
        precondition(sqlite3_open(path.path, &db) == SQLITE_OK)
        sql("UPDATE Files SET domain='HomeDomain', relativePath='\(alt)', fileID='\(altID)' WHERE relativePath='\(catalogueName)'")
        sqlite3_close(db)
        let changedManifest = try aes(Data(contentsOf: path) + Data(repeating: 16, count: 16), key: fileKey, operation: kCCEncrypt)
        try changedManifest.write(to: manifest)
        let alternate = try Backup(folder: root, password: password).hiddenFlags()
        precondition(alternate.flags == hidden.flags)
        let absent = FixtureRecord(catalogueData, prefixed)
        absent.digest = nil
        let recordHex = absent.archive().map { String(format: "%02x", $0) }.joined()
        precondition(sqlite3_open(path.path, &db) == SQLITE_OK)
        sql("UPDATE Files SET file=X'\(recordHex)' WHERE fileID='\(altID)'")
        sqlite3_close(db)
        let absentManifest = try aes(Data(contentsOf: path) + Data(repeating: 16, count: 16), key: fileKey, operation: kCCEncrypt)
        try absentManifest.write(to: manifest)
        let reviewBackup = try Backup(folder: root, password: password)
        do { _ = try reviewBackup.hiddenFlags(); fatalError() } catch CatalogueDigestError.absent {}
        let noFavourites = try reviewBackup.favourites()
        precondition(noFavourites.flags.isEmpty)
        let catalogueURL = altDir.appendingPathComponent(altID)
        try await suggestionTests(reviewBackup, tmp, catalogueURL)
        func largeCatalogue() async throws {
            try catalogueData.write(to: cataloguePath)
            var handle: OpaquePointer?
            precondition(sqlite3_open(cataloguePath.path, &handle) == SQLITE_OK)
            precondition(sqlite3_exec(handle, """
                PRAGMA page_size=65536;
                VACUUM;
                CREATE TABLE ZRESOURCE(ZDATA BLOB);
                INSERT INTO ZRESOURCE VALUES(zeroblob(253*65532));
                """, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(handle)
            let bytes = try Data(contentsOf: cataloguePath)
            precondition(bytes.count == 16 << 20)
            let entry = FixtureRecord(bytes, prefixed)
            entry.digest = nil
            let hex = entry.archive().map { String(format: "%02x", $0) }.joined()
            precondition(sqlite3_open(path.path, &db) == SQLITE_OK)
            sql("UPDATE Files SET file=X'\(hex)' WHERE fileID='\(altID)'")
            sqlite3_close(db)
            try aes(Data(contentsOf: path) + Data(repeating: 16, count: 16), key: fileKey, operation: kCCEncrypt)
                .write(to: manifest)
            let large = try Backup(folder: root, password: password)
            let ciphertext = try aes(bytes + Data(repeating: 16, count: 16), key: fileKey, operation: kCCEncrypt)
            func probe(_ encrypted: Data) throws -> String {
                try encrypted.write(to: catalogueURL)
                do { _ = try large.hiddenSuggestions(diagnoseShort: true); fatalError() }
                catch let issue as CatalogueLengthError {
                    let after = try readLocal(catalogueURL)
                    precondition(after == encrypted && issue.reason == .shorter && issue.probe != nil)
                    if issue.recoverySnapshot != nil {
                        precondition(issue.summary.contains("WAL mode") && issue.summary.contains("integrity_check: ok"))
                    }
                    let text = HiddenStage.catalogue.diagnostic(issue)
                    precondition(!text.contains("IMG_") && !text.contains(altID) && !text.contains("ZASSET"))
                    return text
                }
            }
            for small in [catalogueData, catalogueData + Data(repeating: 16, count: 16)] {
                let result = try probe(aes(small, key: fileKey, operation: kCCEncrypt))
                precondition(result.contains("CAT11S") && result.contains("integrity_check: ok"))
            }
            let partial = try probe(ciphertext.prefix(bytes.count - 65536))
            precondition(partial.contains("Page size: 65536 bytes\nDeclared pages: 256\nAvailable full pages: 255"))
            precondition(partial.contains("integrity_check: not run"))
            let walPath = tmp.appendingPathComponent("wal-fixture.sqlite")
            try catalogueData.write(to: walPath)
            precondition(sqlite3_open(walPath.path, &handle) == SQLITE_OK)
            precondition(sqlite3_exec(handle, "PRAGMA journal_mode=WAL; CREATE TABLE Extra(x); PRAGMA wal_checkpoint(TRUNCATE)",
                                      nil, nil, nil) == SQLITE_OK)
            precondition(sqlite3_close(handle) == SQLITE_OK)
            var wal = try Data(contentsOf: walPath)
            precondition(wal[18] == 2 && wal[19] == 2 && large.inventory.walDiagnostic.hasSuffix(": not listed"))
            let checked = try probe(aes(wal + Data(repeating: 16, count: 16), key: fileKey, operation: kCCEncrypt))
            precondition(checked.contains("main file only, unverified and possibly stale") && checked.contains("integrity_check: ok"), checked)
            try await suggestionTests(large, tmp, catalogueURL, recovery: true)
            func mediaVariant(_ digest: NSData?) throws -> Backup {
                precondition(sqlite3_open(path.path, &db) == SQLITE_OK)
                for name in ["IMG_0001.PNG", "IMG_0003.HEIC", "IMG_0003.MOV", "IMG_0004.JPG", render] {
                    let relative = name == render ? render : dcim + name
                    let media = FixtureRecord(expected[(name as NSString).lastPathComponent]!, prefixed)
                    media.digest = digest
                    let data = media.archive().map { String(format: "%02x", $0) }.joined()
                    sql("UPDATE Files SET file=X'\(data)' WHERE relativePath='\(relative)'")
                }
                sqlite3_close(db)
                try aes(Data(contentsOf: path) + Data(repeating: 16, count: 16), key: fileKey, operation: kCCEncrypt)
                    .write(to: manifest)
                return try Backup(folder: root, password: password)
            }
            let before = try readLocal(manifest)
            try await absentMediaTests(mediaVariant(nil), tmp)
            for count in [0, 19, 20] {
                try await absentMediaTests(mediaVariant(Data(repeating: 7, count: count) as NSData), tmp, invalid: count)
            }
            try before.write(to: manifest)
            wal[4096] = 0xff
            let damaged = try probe(aes(wal, key: fileKey, operation: kCCEncrypt))
            precondition(damaged.contains("consistency errors reported") || damaged.contains("could not complete"))
            let leftovers = try fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)
            precondition(!leftovers.contains { $0.hasPrefix("CatalogueProbe-") })
            print("PASS: CAT11S immutable WAL main file valid and damaged, sidecar status, cleanup, unchanged ciphertext")
            for size in [bytes.count, ciphertext.count] {
                try ciphertext.prefix(size).write(to: catalogueURL)
                let checked = try large.hiddenSuggestions()
                precondition(checked.snapshot == fingerprint(bytes) && checked.flags.flags == hidden.flags)
            }
            for (size, reason) in [(0, CatalogueError.empty), (bytes.count - 16, .shorter),
                                   (ciphertext.count - 1, .alignment), (ciphertext.count + 16, .longer)] {
                try Data(repeating: 0, count: size).write(to: catalogueURL)
                do { _ = try large.hiddenSuggestions(); fatalError() }
                catch let issue as CatalogueLengthError {
                    precondition(issue.reason == reason && issue.actual == size && issue.expected == bytes.count)
                    let delta = reason == .shorter ? "16 bytes shorter" : "32 bytes longer"
                    precondition(HiddenStage.catalogue.diagnostic(issue) == """
                        Hidden items • Stage: catalogue
                        Reason: \(reason.rawValue)
                        Actual (encrypted Photos.sqlite): \(size) bytes
                        Expected (manifest): 16777216 bytes
                        Difference: \(delta)
                        """)
                } catch let issue as CatalogueError {
                    precondition(issue == reason && (reason == .empty || reason == .alignment))
                }
            }
            try ciphertext.write(to: catalogueURL)
            let file = try large.inventory.hiddenCatalogue(suggestions: true)
            var truncated = false
            try expect(.eof) {
                _ = try large.decryptStream(file, mode: .suggestions) { _ in
                    if !truncated { try Data().write(to: catalogueURL); truncated = true }
                }
            }
            precondition(truncated)
            print("PASS: CAT07A 16 MiB SQLite aligned and padded, empty, short, misaligned, oversized and mid-read EOF")
        }
        try await largeCatalogue()
        try absentManifest.write(to: manifest)
        var corrupt = payload
        corrupt[0] ^= 1
        try corrupt.write(to: catalogueURL)
        try expect(.header) { _ = try reviewBackup.hiddenSuggestions() }
        var brokenPages = catalogueData
        brokenPages[100] = 0xff
        try aes(brokenPages + Data(repeating: 16, count: 16), key: fileKey, operation: kCCEncrypt)
            .write(to: catalogueURL)
        try expect(.consistency) { _ = try reviewBackup.hiddenSuggestions() }
        try payload.write(to: catalogueURL)
        try encrypted.write(to: manifest)
        do { _ = try reviewBackup.hiddenSuggestions(); fatalError() } catch HiddenError.changed {}
        print("PASS: alternate encrypted catalogue location, legacy paths, sidecar rejection, digest failure, missing columns and unknown flags")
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
        do {
            let ledger = try Ledger(parent: tmp, outside: root)
            let inspection = Inspection(label: "corrupt", files: summary.items[0].originals, error: Problem.integrity)
            let output = try await backup.exportProblems([inspection], to: tmp, ledger: ledger, progress: { _,_,_ in })
            let entries = try fm.contentsOfDirectory(atPath: output.url.path)
            precondition(output.verified == 0 && output.failed == 1 && entries == ["Report.txt"])
        }
        let partial = try backup.export(summary, to: tmp)
        precondition(partial.url != sample.url && partial.failed == 1 && partial.verified == 5)
        try Data([1]).write(to: root.appendingPathComponent("Manifest.db-wal"))
        do { _ = try Backup(folder: root, password: password); fatalError() } catch Problem.db {}
        print("PASS: encrypted fixture, password rejection, scope, preview, sample, pairing, edits, safe destinations, readback and corruption")
    }
}
