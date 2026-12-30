import Foundation
import ImageIO

func identifier(_ domain: String, _ path: String) -> String {
    sha1(Data("\(domain)-\(path)".utf8)).map { String(format: "%02x", $0) }.joined()
}

struct Media {
    let id: String
    let name: String
    let video: Bool
    let record: FileRecord?
    var eligible: Bool { (record?.size ?? Int64.max) < 512 << 20 }
}

struct Item: Identifiable {
    let id: String
    var originals = [Media]()
    var edits = [Media]()
    var instructions = false
    var files: [Media] { originals + edits }
    var missing: Bool { instructions && edits.isEmpty }
    var kind: String {
        if originals.isEmpty { return "Original not listed" }
        if originals.allSatisfy(\.video) { return "Video" }
        return originals.contains(where: \.video) ? "Live candidate" : "Still"
    }
    var editStatus: String {
        missing ? "Missing rendered edit" : edits.isEmpty ? "" : "\(edits.count) rendered edit file(s)"
    }
}

struct Inventory {
    var groups = [String: Item]()
    var skipped = 0
    var unsupportedPaths = [String]()
    mutating func add(id: String, domain: String, path: String, data: Data) {
        let parts = path.components(separatedBy: "/")
        let mutation = path.hasPrefix("Media/PhotoData/Mutations/DCIM/")
        guard parts.count == (mutation ? 8 : 4),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains(":") &&
                  $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              let name = parts.last, id == identifier(domain, path)
        else { skipped += 1; unsupportedPaths.append(path); return }
        let ext = (name as NSString).pathExtension.lowercased()
        let stem = (name as NSString).deletingPathExtension.uppercased()
        let editedName = stem.hasPrefix("IMG_E") && stem.count == 9 && stem.suffix(4).allSatisfy(\.isNumber)
        let base = mutation ? parts[5].uppercased() : editedName ? "IMG_" + stem.suffix(4) : stem
        let group = "\(domain)/\(parts[mutation ? 4 : 2])/\(base)"
        if ext == "aae" || (mutation && name.lowercased() == "adjustments.plist") {
            groups[group, default: Item(id: group)].instructions = true
            return
        }
        let movie = ["mov", "mp4", "m4v"].contains(ext)
        guard movie || ["jpg","jpeg","heic","heif","png","gif","tif","tiff","dng","avif"].contains(ext),
              !mutation || (parts[6] == "Adjustments" && stem == "FULLSIZERENDER")
        else { skipped += 1; unsupportedPaths.append(path); return }
        let file = Media(id: id, name: name, video: movie, record: try? FileRecord.parse(data))
        if mutation || editedName {
            groups[group, default: Item(id: group)].edits.append(file)
        } else {
            groups[group, default: Item(id: group)].originals.append(file)
        }
    }

    var items: [Item] { groups.values.sorted { $0.id < $1.id } }
    func sample(_ items: [Item]) -> [Item] {
        let eligible = items.filter { !$0.originals.isEmpty && $0.originals.allSatisfy(\.eligible) }
        var result = [Item]()
        if let edit = eligible.first(where: { !$0.edits.isEmpty && $0.edits.allSatisfy(\.eligible) })
            ?? eligible.first(where: { $0.instructions || !$0.edits.isEmpty }) {
            result.append(edit)
        }
        for kind in ["Still", "Video", "Live candidate"] {
            if let item = eligible.first(where: { $0.kind == kind && !$0.instructions && $0.edits.isEmpty })
                ?? eligible.first(where: { $0.kind == kind && $0.id != result.first?.id }) {
                result.append(item)
            }
        }
        return result
    }
}

struct Summary {
    let items: [Item]
    let sample: [Item]
    let text: String
    let missing: [String]
    let counts: [String: Int]
    let fileCount, renders, skipped, unsupported: Int
    let estimated: String
    init(_ inventory: Inventory) {
        items = inventory.items
        sample = inventory.sample(items)
        missing = items.filter(\.missing).map(\.id)
        counts = Dictionary(grouping: items, by: \.kind).mapValues(\.count)
        let files = items.flatMap(\.files)
        fileCount = files.count
        renders = items.flatMap(\.edits).count
        skipped = inventory.skipped
        unsupported = files.filter { !$0.eligible }.count
        let size = files.compactMap(\.record?.size).reduce(Int64(0)) { $0 + min($1, 1 << 45) }
        estimated = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        text = """
        \(counts["Still", default: 0]) stills    \(counts["Video", default: 0]) videos    \(counts["Live candidate", default: 0]) Live candidates
        \(fileCount) listed media files including \(renders) renders. Estimated size (known records): \(estimated).
        \(missing.count) missing renders • \(counts["Original not listed", default: 0]) groups without originals
        \(skipped) unrecognized entries • \(unsupported) unsupported for sample (record or ≥512 MiB)
        """
    }
}

struct SampleResult {
    let url: URL
    let verified: Int
    let failed: Int
}

extension Backup {
    func bytes(_ file: Media) throws -> Data {
        guard let record = file.record, let encryption = record.encryption, file.eligible else { throw Problem.metadata }
        let url = root.appendingPathComponent(String(file.id.prefix(2))).appendingPathComponent(file.id)
        let encrypted = try readLocal(url)
        guard (0...16).contains(Int64(encrypted.count) - record.size) else { throw Problem.integrity }
        var data = try aes(encrypted, key: bag.key(encryption, protection: record.protection))
        data.count = Int(record.size)
        if let digest = record.digest, !digest.isEmpty, digest != sha1(data) { throw Problem.integrity }
        return data
    }

    func thumbnail(_ file: Media) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(try bytes(file) as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 480
              ] as CFDictionary) else { throw Problem.metadata }
        return image
    }

    func export(_ summary: Summary, to folder: URL) throws -> SampleResult {
        let parent = try physicalFolder(folder)
        var relation = FileManager.URLRelationship.other
        try FileManager.default.getRelationship(&relation, ofDirectoryAt: root, toItemAt: parent)
        guard relation == .other, !parent.pathComponents.contains(where: { $0.lowercased().hasSuffix(".photoslibrary") }),
              try parent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true,
              !summary.sample.isEmpty else { throw Problem.destination }
        let output = parent.appendingPathComponent("Photo sample \(UUID().uuidString)")
        guard mkdir(output.path, 0o700) == 0 else { throw Problem.destination }
        var report = [summary.text, "Live candidates are matched by folder and stem only.",
                      "Missing rendered edits (full inventory):"] + summary.missing
        var verified = 0
        var failed = 0
        for (label, edited) in [("Originals", false), ("Edits", true)] {
            let category = output.appendingPathComponent(label)
            guard mkdir(category.path, 0o700) == 0 else { throw Problem.write }
            for (index, item) in summary.sample.enumerated() {
                let files = edited ? item.edits : item.originals
                if files.isEmpty { continue }
                let directory = category.appendingPathComponent(String(index + 1))
                guard mkdir(directory.path, 0o700) == 0 else { throw Problem.write }
                report.append("\(label)/\(index + 1): \(item.id) (\(item.kind))")
                for file in files {
                    let target = directory.appendingPathComponent(file.name)
                    do {
                        let original = try bytes(file)
                        try original.write(to: target, options: .withoutOverwriting)
                        guard try readLocal(target) == original else { throw Problem.write }
                        let digest = file.record?.digest?.count == 20 ? "SHA-1 matched" : "no source digest"
                        report.append("Verified size and readback, \(digest): \(file.name)")
                        verified += 1
                    } catch {
                        failed += 1
                        report.append("FAILED: \(file.name) - \((error as? Problem ?? .write).rawValue)")
                    }
                }
            }
        }
        try Data(report.joined(separator: "\n").utf8).write(to: output.appendingPathComponent("Report.txt"), options: .withoutOverwriting)
        return SampleResult(url: output, verified: verified, failed: failed)
    }
}
