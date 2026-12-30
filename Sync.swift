import Foundation

enum SyncError: String, Error {
    case denied = "Full Photos access is required for duplicate checks. See System Settings > Privacy & Security > Photos."
    case album = "The destination album is ambiguous, unavailable or not writable. Check Photos and preflight again."
    case changed = "The library or source changed. Run preflight again."
    case pending = "Previous import missing or unconfirmed. Review in Photos; not retried automatically."
    case inaccessible = "Previously imported asset still present, but its original could not be verified. Review in Photos."
    case large = "Resource exceeds the 8 GiB sync limit."
    case storage = "Cannot safely stage files or update sync history. Check disk space and permissions."
    case busy = "Cannot lock local sync history. Close any other sync and try again."
    case format = "Unsupported or unreadable media."
    case pair = "Ambiguous group or missing/mismatched Live Photo identifiers. Review separately."
    case uncertain = "Possible existing or partial match. Review in Photos; excluded."
    case rejected = "Photos rejected this import. Check format and space; preflight to retry."
    case unverified = "Commit or album membership unverified. Check Photos and run preflight again."
}

func reason(_ error: Error) -> String {
    if error is CancellationError { return "Cancelled." }
    if let issue = error as? SyncError { return issue.rawValue }
    if let problem = error as? Problem { return problem.rawValue }
    let ns = error as NSError
    return "Read, storage or media error (\(ns.domain) \(ns.code))."
}

let albumTitle = "Recovered iPhone Media"
typealias ProgressUpdate = (String, Int, Int) async -> Void
typealias StageMedia = (Media, URL) async throws -> Staged

struct Candidate {
    let files: [Media]
    let hashes: [String]
    let date: Date?
    let edited: Bool
    let label: String
    var identity: String { hashes.joined(separator: ":") }
    var kind: String { files.count == 2 ? "Live Photo" : files[0].video ? "Video" : "Photo" }

    init(_ parts: [Staged], edited: Bool, group: String) throws {
        guard let first = parts.first, parts.count <= 2 else { throw SyncError.pair }
        if parts.count == 2 {
            guard !first.file.video, parts[1].file.video, let id = first.signature.pairingID,
                  id == parts[1].signature.pairingID else { throw SyncError.pair }
        }
        files = parts.map(\.file)
        hashes = parts.map(\.signature.hash)
        date = parts.compactMap(\.signature.capture).first ?? first.file.record?.fileDate
        self.edited = edited
        label = "\(group) • \(files.map(\.name).joined(separator: " + "))" + (edited ? " (render)" : "")
    }
}

struct LibraryIndex {
    var assets = Set<String>()
    var exact = [String: String]()
    var components = Set<String>()
    var unavailable = Set<String>()
    var unavailableDates = Set<Int>()
    var unreadable = 0
    var albumExists = false

    func uncertain(_ candidate: Candidate) -> Bool {
        if !components.isDisjoint(with: candidate.hashes) { return true }
        if candidate.files.contains(where: { unavailable.contains($0.name.lowercased()) }) { return true }
        if let date = candidate.date, unavailableDates.contains(Int(date.timeIntervalSince1970)) { return true }
        return false
    }
}

protocol PhotoStore: AnyObject {
    func authorize() async throws
    func index(progress: ProgressUpdate) async throws -> LibraryIndex
    func validate() throws
    func insert(_ candidate: Candidate, resources: [Staged]) async throws -> String
}

struct SyncPlan {
    var ready = [Candidate]()
    var issues = [String]()
    var existing = 0
    var repeated = 0
    var unavailable = 0
    var albumExists = false
    var bytes: Int64 = 0
    var totals: String {
        let live = ready.filter { $0.files.count == 2 }.count
        let videos = ready.filter { $0.kind == "Video" }.count
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return """
        \(ready.count) ready (\(size)): \(ready.count - live - videos) photos, \(videos) videos, \(live) Live Photos, including \(ready.filter(\.edited).count) renders.
        \(existing) already present • \(repeated) repeated in backup • \(issues.count) issues • \(unavailable) library assets not fully readable.
        """
    }
}

struct SyncResult {
    var verified = 0
    var failed = [String]()
    var stopped: String?
    var requested: Int
    var text: String {
        let remaining = requested - verified - failed.count
        return "\(verified) of \(requested) verified • \(failed.count) failed/unconfirmed • \(remaining) not attempted. " +
            (stopped ?? "") + (verified < requested ? " Review issues and preflight again to resume." : "")
    }
}

final class SyncSession {
    let store: PhotoStore
    let ledger: Ledger
    let stage: StageMedia
    private var active = false
    private var planned = [Candidate]()

    init(store: PhotoStore, ledger: Ledger, stage: @escaping StageMedia) {
        self.store = store
        self.ledger = ledger
        self.stage = stage
    }

    func preflight(_ items: [Item], edits: Bool, unsupported: [String] = [],
                   progress: ProgressUpdate) async throws -> SyncPlan {
        active = false
        try await store.authorize()
        try Task.checkCancellation()
        let index = try await store.index(progress: progress)
        var plan = SyncPlan()
        plan.albumExists = index.albumExists
        plan.unavailable = index.unreadable
        plan.issues = unsupported.map { "\($0): unsupported entry" }
        var seen = Set<String>()
        var components = Set<String>()
        for (i, item) in items.enumerated() {
            try Task.checkCancellation()
            await progress("Checking backup", i + 1, items.count)
            if item.missing { plan.issues.append("\(item.id): edit instructions only; no render") }
            if item.originals.isEmpty { plan.issues.append("\(item.id): no original listed") }
            for (files, edited) in Self.groups(item.originals, edited: false) +
                (edits ? Self.groups(item.edits, edited: true) : []) {
                let label = "\(item.id) \(files.map(\.name).joined(separator: ", "))"
                do {
                    guard files.count <= 2 else { throw SyncError.pair }
                    let ordered = files.sorted { !$0.video && $1.video }
                    let candidate = try await ledger.withFiles(ordered, stage: stage) {
                        try Candidate($0, edited: edited, group: item.id)
                    }
                    let identity = candidate.identity
                    if let match = index.exact[identity], index.assets.contains(match) {
                        plan.existing += 1
                        continue
                    }
                    if let previous = try ledger.lookup(identity) {
                        throw index.assets.contains(previous) ? SyncError.inaccessible : SyncError.pending
                    }
                    if index.uncertain(candidate) { throw SyncError.uncertain }
                    if !seen.insert(identity).inserted { plan.repeated += 1; continue }
                    guard components.isDisjoint(with: candidate.hashes) else { throw SyncError.uncertain }
                    components.formUnion(candidate.hashes)
                    plan.ready.append(candidate)
                    plan.bytes += files.compactMap(\.record?.size).reduce(0, +)
                } catch is CancellationError { throw CancellationError() }
                catch SyncError.storage { throw SyncError.storage }
                catch { plan.issues.append("\(label): \(reason(error))") }
            }
        }
        try Task.checkCancellation()
        try store.validate()
        planned = plan.ready
        active = true
        return plan
    }

    private static func groups(_ files: [Media], edited: Bool) -> [([Media], Bool)] {
        if files.contains(where: \.video) && files.contains(where: { !$0.video }) {
            return [(files, edited)]
        }
        return files.sorted { $0.name < $1.name }.map { ([$0], edited) }
    }

    func confirm(firstFive: Bool, progress: ProgressUpdate) async -> SyncResult {
        let batch = planned.prefix(firstFive ? 5 : planned.count)
        var result = SyncResult(requested: batch.count)
        guard active else { result.stopped = SyncError.changed.rawValue; return result }
        active = false
        for (i, candidate) in batch.enumerated() {
            if Task.isCancelled { result.stopped = "Cancelled."; break }
            await progress("Importing", i + 1, batch.count)
            do {
                try await ledger.withFiles(candidate.files, stage: stage) { parts in
                    guard parts.map(\.signature.hash) == candidate.hashes else { throw SyncError.changed }
                    try store.validate()
                    try Task.checkCancellation()
                    // Separate durable intent from commit. Only a definite rejection
                    // permits an automatic retry after a fresh preflight.
                    try ledger.save(candidate.identity, asset: "")
                    let asset: String
                    do { asset = try await store.insert(candidate, resources: parts) }
                    catch SyncError.rejected {
                        try ledger.rejected(candidate.identity)
                        throw SyncError.rejected
                    }
                    try ledger.save(candidate.identity, asset: asset)
                }
                result.verified += 1
            } catch is CancellationError { result.stopped = "Cancelled."; break }
            catch {
                result.failed.append("\(candidate.label): \(reason(error))")
                if (error as? SyncError) != .rejected {
                    result.stopped = reason(error)
                    break
                }
            }
        }
        return result
    }
}
