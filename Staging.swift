import Foundation
import CryptoKit
import CommonCrypto
import AVFoundation
import ImageIO

struct Signature {
    let hash: String
    let pairingID: UUID?
    let capture: Date?
}

struct Staged {
    let file: Media
    let url: URL
    let signature: Signature
}

func copyVerified(_ part: Staged, to target: URL) throws {
    let fd = open(target.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0o600)
    guard fd >= 0 else { throw Problem.write }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
        let input = try FileHandle(forReadingFrom: part.url)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            try handle.write(contentsOf: chunk)
        }
        try handle.seek(toOffset: 0)
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        guard Data(hash.finalize()).base64EncodedString() == part.signature.hash else { throw Problem.write }
        try handle.close()
    } catch {
        try FileManager.default.removeItem(at: target)
        throw error
    }
}

extension Backup {
    // A generation is meaningful only for the same inode on the same volume.
    // A missing version disables reuse, not the normal full verification path.
    func sourceVersion(_ files: [Media], edited: Bool) -> String? {
        var fields = [sourceScope, String(edited)]
        for file in files {
            guard let record = file.record, let digest = record.digest, digest.count == 20,
                  let encryption = record.encryption, record.size <= 8 << 30 else { return nil }
            let url = root.appendingPathComponent(String(file.id.prefix(2))).appendingPathComponent(file.id)
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size % 16 == 0, (0...16).contains(info.st_size - record.size),
                  let values = try? url.resourceValues(forKeys: [.generationIdentifierKey, .volumeUUIDStringKey]),
                  let volume = values.volumeUUIDString,
                  let generation = values.generationIdentifier as? Data, !generation.isEmpty else { return nil }
            fields += [volume, String(info.st_ino), String(info.st_birthtimespec.tv_sec),
                       String(info.st_birthtimespec.tv_nsec), generation.base64EncodedString(),
                       file.id, String(file.video), String(record.size), String(record.protection ?? 0),
                       digest.base64EncodedString(), encryption.base64EncodedString()]
        }
        return fingerprint(Data(fields.joined(separator: "\0").utf8))
    }

    // Write only the declared plaintext length; Finder's AES block padding isn't media.
    func stream(_ file: Media, to url: URL) throws -> String {
        let outputFD = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0o600)
        guard outputFD >= 0 else { throw SyncError.storage }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? output.close() }
        let hash = try decryptStream(file) { buffer in
            try output.write(contentsOf: buffer)
            ImportStatus.current?.advance(buffer.count)
            Diagnostics.current?.update { $0.cumulativeStagedBytes += Int64(buffer.count) }
        }
        try output.close()
        return hash
    }

    enum StreamMode { case media, catalogue, suggestions }

    func decryptStream(_ file: Media, mode: StreamMode = .media, diagnoseShort: Bool = false,
                       recovery: String? = nil, recovered: (Favourites) -> Void = { _ in },
                       consume: (Data) throws -> Void) throws -> String {
        func failure(_ issue: CatalogueError, _ ordinary: Problem = .integrity) -> Error {
            if mode == .media { return ordinary }
            return issue
        }
        guard let record = file.record, let encryption = record.encryption else { throw Problem.metadata }
        switch mode {
        case .media: break
        case .catalogue:
            guard record.digest?.count == 20 else { throw record.digestIssue ?? CatalogueDigestError.mismatch }
        case .suggestions:
            guard record.digestIssue == .absent, record.digest == nil else {
                throw record.digestIssue ?? CatalogueDigestError.mismatch
            }
        }
        guard record.size <= 8 << 30 else { throw SyncError.large }
        let source = root.appendingPathComponent(String(file.id.prefix(2))).appendingPathComponent(file.id)
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw failure(.inaccessible, .file) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure(.stat) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw failure(.shape) }
        guard info.st_size > 0 else { throw failure(.empty) }
        guard info.st_size % 16 == 0 else { throw failure(.alignment) }
        guard (0...16).contains(info.st_size - record.size) else {
            if mode == .media { throw Problem.integrity }
            var mismatch = CatalogueLengthError(actual: info.st_size, expected: record.size)
            if diagnoseShort, info.st_size < record.size, record.size <= 1 << 30 {
                try Task.checkCancellation()
                var scratch = Data(capacity: Int(info.st_size))
                defer { scratch.resetBytes(in: 0..<scratch.count) }
                do {
                    try decryptBlocks(input, length: info.st_size, record: record, encryption: encryption,
                                      mode: mode) { scratch.append($0) }
                    try Task.checkCancellation()
                    let snapshot = mode == .suggestions ? fingerprint(scratch) : nil
                    mismatch.probe = try CatalogueProbe.inspect(&scratch, outside: root) { db in
                        guard let snapshot else { return }
                        guard !inventory.catalogueSharedMemory else {
                            mismatch.schemaFailure = .sharedMemory
                            return
                        }
                        if let recovery, recovery != snapshot { throw HiddenError.changed }
                        do {
                            let rows = try Favourites.readRows(db, inventory: inventory, hiddenOnly: true,
                                                              schemaOnly: recovery == nil)
                            try Task.checkCancellation()
                            mismatch.recoverySnapshot = snapshot
                            if recovery != nil { recovered(rows) }
                        } catch let issue as CatalogueError { mismatch.schemaFailure = issue }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch let issue as CatalogueError { mismatch.probe = .failed(issue) }
            }
            throw mismatch
        }
        var identity = SHA256()
        var checksum = Insecure.SHA1()
        var remaining = record.size
        try decryptBlocks(input, length: info.st_size, record: record, encryption: encryption, mode: mode) { block in
            let buffer = block.prefix(min(block.count, Int(remaining)))
            remaining -= Int64(buffer.count)
            identity.update(data: buffer)
            checksum.update(data: buffer)
            try consume(buffer)
        }
        guard remaining == 0 else { throw failure(.output) }
        if let digest = record.digest, !digest.isEmpty, digest != Data(checksum.finalize()) {
            if mode != .media { throw CatalogueDigestError.mismatch }
            throw Problem.integrity
        }
        return Data(identity.finalize()).base64EncodedString()
    }

    private func decryptBlocks(_ input: FileHandle, length total: Int64, record: FileRecord,
                               encryption: Data, mode: StreamMode, consume: (Data) throws -> Void) throws {
        func failure(_ issue: CatalogueError, _ ordinary: Problem = .integrity) -> Error {
            if mode == .media { return ordinary }
            return issue
        }
        let key: Data
        do { key = try bag.key(encryption, protection: record.protection) }
        catch where mode != .media { throw CatalogueError.key }
        var cryptor: CCCryptorRef?
        let status = key.withUnsafeBytes {
            CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                            $0.baseAddress, $0.count, nil, &cryptor)
        }
        guard status == kCCSuccess, let cryptor else { throw failure(.setup) }
        defer { CCCryptorRelease(cryptor) }
        var length = total
        var produced = 0
        while length > 0 {
            try Task.checkCancellation()
            try autoreleasepool {
                let next: Data?
                do { next = try input.read(upToCount: min(1 << 20, Int(length))) }
                catch where mode != .media { throw CatalogueError.read }
                guard let chunk = next, !chunk.isEmpty else { throw failure(.eof, .file) }
                length -= Int64(chunk.count)
                var buffer = Data(count: chunk.count + 16)
                var written = 0
                let code = buffer.withUnsafeMutableBytes { out in
                    chunk.withUnsafeBytes { bytes in
                        CCCryptorUpdate(cryptor, bytes.baseAddress, bytes.count, out.baseAddress, out.count, &written)
                    }
                }
                guard code == kCCSuccess else { throw failure(.update) }
                produced += written
                buffer.count = written
                try consume(buffer)
            }
        }
        if mode != .media {
            // No automatic padding: every encrypted block must have been emitted by Update.
            var tail = [UInt8](repeating: 0, count: 16)
            var count = 0
            guard CCCryptorFinal(cryptor, &tail, 16, &count) == kCCSuccess, count == 0 else {
                throw CatalogueError.final
            }
            guard produced == total else { throw CatalogueError.output }
        }
    }

    func stage(_ file: Media, at url: URL) async throws -> Staged {
        ImportStatus.current?.phase(file.video ? "Decrypting video" : "Decrypting photo", diagnostic: .decrypt)
        let hash = try stream(file, to: url)
        try Task.checkCancellation()
        ImportStatus.current?.phase(file.video ? "Reading video metadata" : "Reading photo metadata", diagnostic: .metadata)
        let signature: Signature
        if file.video {
            let movie = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            let wait = ReadWait<Signature>(.metadataTimeout)
            signature = try await wait.wait {
                let task = Task {
                    do {
                        guard try await !movie.loadTracks(withMediaType: .video).isEmpty else { throw SyncError.format }
                        guard wait.pulse() else { return }
                        let tags = try await movie.loadMetadata(for: .quickTimeMetadata)
                        guard wait.pulse() else { return }
                        let identifiers = AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .quickTimeMetadataContentIdentifier)
                        let raw = try await identifiers.first?.load(.stringValue)
                        guard wait.pulse() else { return }
                        let date = try await movie.load(.creationDate)?.load(.dateValue)
                        wait.finish(.success(Signature(hash: hash, pairingID: raw.flatMap(UUID.init(uuidString:)), capture: date)))
                    } catch { wait.finish(.failure(error)) }
                }
                return {
                    Task.detached {
                        task.cancel()
                        movie.cancelLoading()
                    }
                }
            }
        } else {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            else { throw SyncError.format }
            let apple = tags[kCGImagePropertyMakerAppleDictionary] as? [String: Any]
            let exif = tags[kCGImagePropertyExifDictionary] as? [CFString: Any]
            var date: Date?
            if let text = exif?[kCGImagePropertyExifDateTimeOriginal] as? String {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                let offset = exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String ?? ""
                formatter.dateFormat = "yyyy:MM:dd HH:mm:ss" + (offset.isEmpty ? "" : "XXXXX")
                date = formatter.date(from: text + offset)
            }
            signature = Signature(hash: hash, pairingID: (apple?["17"] as? String).flatMap(UUID.init(uuidString:)), capture: date)
        }
        return Staged(file: file, url: url, signature: signature)
    }
}
