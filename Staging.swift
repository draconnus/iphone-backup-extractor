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

extension Backup {
    // Write only the declared plaintext length; Finder's AES block padding isn't media.
    func stream(_ file: Media, to url: URL) throws -> String {
        guard let record = file.record, let encryption = record.encryption else { throw Problem.metadata }
        guard record.size <= 8 << 30 else { throw SyncError.large }
        let source = root.appendingPathComponent(String(file.id.prefix(2))).appendingPathComponent(file.id)
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw Problem.file }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size % 16 == 0, (0...16).contains(info.st_size - record.size) else { throw Problem.integrity }
        let key = try bag.key(encryption, protection: record.protection)
        var cryptor: CCCryptorRef?
        let status = key.withUnsafeBytes {
            CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                            $0.baseAddress, $0.count, nil, &cryptor)
        }
        guard status == kCCSuccess, let cryptor else { throw Problem.integrity }
        defer { CCCryptorRelease(cryptor) }
        let outputFD = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0o600)
        guard outputFD >= 0 else { throw SyncError.storage }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? output.close() }
        var identity = SHA256()
        var checksum = Insecure.SHA1()
        var remaining = record.size
        var length = info.st_size
        while length > 0 {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let chunk = try input.read(upToCount: min(1 << 20, Int(length))), !chunk.isEmpty
                else { throw Problem.file }
                length -= Int64(chunk.count)
                var buffer = Data(count: chunk.count + 16)
                var written = 0
                let code = buffer.withUnsafeMutableBytes { out in
                    chunk.withUnsafeBytes { bytes in
                        CCCryptorUpdate(cryptor, bytes.baseAddress, bytes.count, out.baseAddress, out.count, &written)
                    }
                }
                guard code == kCCSuccess else { throw Problem.integrity }
                buffer.count = min(written, Int(remaining))
                remaining -= Int64(buffer.count)
                identity.update(data: buffer)
                checksum.update(data: buffer)
                try output.write(contentsOf: buffer)
            }
        }
        guard remaining == 0 else { throw Problem.integrity }
        if let digest = record.digest, !digest.isEmpty, digest != Data(checksum.finalize()) { throw Problem.integrity }
        try output.close()
        return Data(identity.finalize()).base64EncodedString()
    }

    func stage(_ file: Media, at url: URL) async throws -> Staged {
        let hash = try stream(file, to: url)
        let signature: Signature
        if file.video {
            let movie = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            guard try await !movie.loadTracks(withMediaType: .video).isEmpty else { throw SyncError.format }
            let tags = try await movie.loadMetadata(for: .quickTimeMetadata)
            let identifiers = AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .quickTimeMetadataContentIdentifier)
            let raw = try await identifiers.first?.load(.stringValue)
            let date = try await movie.load(.creationDate)?.load(.dateValue)
            signature = Signature(hash: hash, pairingID: raw.flatMap(UUID.init(uuidString:)), capture: date)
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
