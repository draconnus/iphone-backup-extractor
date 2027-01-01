import Foundation
import CryptoKit

enum SyncError: String, Error {
    case needsDeep = "Quick needs a valid local comparison database for this System Photo Library. Choose Deep and run preflight."
    case denied = "Full Photos access is required for duplicate checks. See System Settings > Privacy & Security > Photos."
    case album = "The destination album is ambiguous, unavailable or not writable. Check Photos and preflight again."
    case changed = "This plan is no longer active. Run preflight again."
    case sourceChanged = "Backup contents changed after preflight. Check the backup copy and preflight again."
    case history = "Photos change history is unavailable. Run preflight again."
    case outsideChange = "Photos assets were added or removed outside this import. Run preflight again."
    case originalChanged = "An updated Photos original changed or could not be verified. Run preflight again."
    case overlap = "A changed Photos asset matches this item or one of its components. Nothing was added for this item. Preflight again."
    case busyLibrary = "Photos is still changing. Wait for updates to finish and preflight again."
    case bulkChange = "Too many Photos updates lack confirmed metadata-only changes. No write submitted for this item. Let Photos settle and preflight again."
    case pending = "Previous import missing or unconfirmed. Review in Photos; not retried automatically."
    case inaccessible = "Previously imported asset still present, but its original could not be verified. Review in Photos."
    case large = "Resource exceeds the 8 GiB sync limit."
    case storage = "Cannot safely stage files or update sync history. Check disk space and permissions."
    case busy = "Cannot lock local sync history. Close any other sync and try again."
    case format = "Unsupported or unreadable media."
    case metadataTimeout = "Media metadata stopped responding. No write submitted. Check this file separately."
    case resourceTimeout = "A Photos original stopped responding during comparison. Check local availability and preflight again."
    case pair = "Ambiguous group or missing/mismatched Live Photo identifiers. Review separately."
    case uncertain = "Possible existing or partial match. Review in Photos; excluded."
    case rejected = "Photos rejected this import. Check format and space; preflight to retry."
    case unverified = "Commit or album membership unverified. Check Photos and run preflight again."
    case favouriteWrite = "Favourite changes unconfirmed. Check Photos and preflight again."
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
typealias SourceVersion = ([Media], Bool) -> String?

final class ImportStatus: @unchecked Sendable {
    @TaskLocal static var current: ImportStatus?
    struct Snapshot {
        var item = ""
        var phase = "Starting"
        var started = ContinuousClock.now
        var last = ContinuousClock.now
        var bytes: Int64 = 0
        var writing = false
        var validationStart: ContinuousClock.Instant?
        var checked = 0
        var total = 0
        var resources = 0
        var pass = 0
        var metadataChecks = 0
    }
    private let lock = NSLock()
    private var state = Snapshot()
    var snapshot: Snapshot { lock.withLock { state } }

    func begin(_ item: String) {
        lock.withLock { state = Snapshot(item: item, phase: "Preparing files") }
    }

    func phase(_ label: String, writing: Bool = false, diagnostic: DiagnosticPhase? = nil) {
        if let diagnostic { Diagnostics.current?.enter(diagnostic) }
        lock.withLock {
            state.phase = label
            state.writing = writing
            state.last = .now
            state.bytes = 0
            state.validationStart = nil
        }
    }

    func scheduleChecks(_ count: Int) {
        lock.withLock {
            state.validationStart = state.validationStart ?? .now
            state.total += count
            state.pass += 1
            state.last = .now
        }
    }

    func startResource() {
        lock.withLock {
            state.resources += 1
            state.last = .now
        }
    }

    func metadata(_ count: Int) {
        lock.withLock {
            state.metadataChecks = count
            state.last = .now
        }
    }

    func verifiedAsset() {
        lock.withLock {
            state.checked += 1
            state.last = .now
        }
    }

    func advance(_ bytes: Int) {
        lock.withLock {
            state.bytes += Int64(bytes)
            state.last = .now
        }
    }
}

// For read-only operations only. Cancellation must not depend on a provider
// delivering a final callback. The first terminal event owns the continuation.
final class ReadWait<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var ended = false
    private var last = ContinuousClock.now
    private var stop: (@Sendable (Bool) -> Void)?
    private var abort = false
    private let timeout: SyncError
    private let idle: Duration

    init(_ timeout: SyncError, idle: Duration = .seconds(readIdleSeconds)) {
        self.timeout = timeout
        self.idle = idle
    }

    @discardableResult func pulse(at now: ContinuousClock.Instant = .now) -> Bool {
        lock.withLock {
            guard !ended else { return false }
            last = now
            return true
        }
    }

    func finish(_ result: Result<Value, Error>, expireAt: ContinuousClock.Instant? = nil, cancelProvider: Bool = false) {
        let completion = lock.withLock { () -> (CheckedContinuation<Value, Error>?, (@Sendable (Bool) -> Void)?) in
            guard !ended else { return (nil, nil) }
            if let now = expireAt, now - last < idle { return (nil, nil) }
            ended = true
            abort = cancelProvider
            if case .failure = result { abort = true }
            defer { continuation = nil; stop = nil }
            return (continuation, stop)
        }
        if case .failure = result { completion.1?(true) }
        else { completion.1?(cancelProvider) }
        completion.0?.resume(with: result)
    }

    func check(at now: ContinuousClock.Instant = .now) {
        finish(.failure(timeout), expireAt: now)
    }

    func wait(start: () -> @Sendable () -> Void) async throws -> Value {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard lock.withLock({
                    guard !ended else { return false }
                    self.continuation = continuation
                    last = .now
                    return true
                }) else { continuation.resume(throwing: CancellationError()); return }
                let timer = Task {
                    while !Task.isCancelled {
                        let deadline = lock.withLock { last + idle }
                        do { try await Task.sleep(until: deadline, clock: .continuous) }
                        catch { return }
                        check()
                        if lock.withLock({ ended }) { return }
                    }
                }
                let cancel = start()
                let cleanup: @Sendable (Bool) -> Void = { abort in
                    timer.cancel()
                    if abort { cancel() }
                }
                let finished = lock.withLock { () -> Bool? in
                    guard !ended else { return abort }
                    stop = cleanup
                    return nil
                }
                if let finished { cleanup(finished) }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }
}

struct ScanProgress {
    private var last: ContinuousClock.Instant?

    mutating func due(_ count: Int, _ total: Int, now: ContinuousClock.Instant = .now) -> Bool {
        if let last, count != total, now - last < .milliseconds(100) { return false }
        last = now
        return true
    }
}

struct AssetRead: Sendable {
    let evidence: OriginalEvidence
    var complete = true
    var names = [String]()
    var date: Int?
}

struct ScanAsset: Sendable {
    let id: String
    let kind: String
    let version: String?
    let read: @Sendable () async throws -> AssetRead
}

enum PhotoScan {
    // Only the parent mutates the index. Bound both active requests and the
    // out-of-order buffer, even if the first movie takes minutes to read.
    static func run(count: Int, previous: ScanCache, cursor: Data?, changes: (Data) throws -> Set<String>,
                    asset: (Int) -> ScanAsset, progress: ProgressUpdate) async throws -> LibraryIndex {
        var index = LibraryIndex()
        index.cursor = cursor
        var eligible = [String: OriginalEvidence]()
        var changed = Set<String>()
        if cursor != nil, let old = previous.cursor {
            do {
                changed = try changes(old)
                eligible = previous.resources
            } catch {
                try Task.checkCancellation()
                await progress("Photos history unavailable. Checking all originals", 0, 1)
            }
        }
        var clock = ScanProgress()
        var finished = 0
        if clock.due(0, count) { await progress("Checking Photos", 0, count) }
        for start in stride(from: 0, to: count, by: 64) {
            var batch = [(ScanAsset, String?)]()
            var results = [Int: AssetRead]()
            var misses = [Int]()
            for i in start..<min(start + 64, count) {
                try Task.checkCancellation()
                let entry = asset(i)
                let key = entry.version.map { fingerprint(Data("full-v2\0\(entry.id)\0\(entry.kind)\0\($0)".utf8)) }
                let slot = batch.count
                batch.append((entry, key))
                if let key, !changed.contains(entry.id), let saved = eligible[key],
                   saved.kind == entry.kind, saved.valid {
                    results[slot] = AssetRead(evidence: saved)
                    index.reused += saved.hashes.count + saved.alternates.count
                    finished += 1
                } else {
                    misses.append(slot)
                }
            }
            if !misses.isEmpty {
                try await withThrowingTaskGroup(of: (Int, AssetRead).self) { group in
                    var pending = misses.makeIterator()
                    for _ in 0..<min(4, misses.count) {
                        guard let slot = pending.next() else { break }
                        let read = batch[slot].0.read
                        group.addTask { try Task.checkCancellation(); return (slot, try await read()) }
                    }
                    while let (slot, value) = try await group.next() {
                        try Task.checkCancellation()
                        results[slot] = value
                        finished += 1
                        if finished < count, clock.due(finished, count) {
                            await progress("Checking Photos (\(index.reused) cached)", finished, count)
                        }
                        if let next = pending.next() {
                            let read = batch[next].0.read
                            group.addTask { try Task.checkCancellation(); return (next, try await read()) }
                        }
                    }
                }
            }
            for (slot, (entry, key)) in batch.enumerated() {
                guard let value = results[slot] else { throw SyncError.history }
                let evidence = value.evidence
                index.assets.insert(entry.id)
                for hash in evidence.hashes + evidence.alternates where index.components.contains(hash) {
                    index.shared.insert(hash)
                }
                index.components.formUnion(evidence.hashes)
                index.components.formUnion(evidence.alternates)
                if evidence.hashes.count == (entry.kind == "Live Photo" ? 2 : 1) {
                    index.exact[evidence.hashes.joined(separator: ":")] = entry.id
                }
                if value.complete && evidence.valid {
                    index.baseline[entry.id] = evidence
                    if let key { index.resources[key] = evidence }
                } else {
                    index.unreadable += 1
                    index.unavailable.formUnion(value.names)
                    if let date = value.date { index.unavailableDates.insert(date) }
                }
            }
            if clock.due(finished, count) {
                await progress("Checking Photos (\(index.reused) cached)", finished, count)
            }
        }
        try Task.checkCancellation()
        return index
    }
}

struct SourceIdentity: Codable {
    let hashes: [String]
    let usesManifestDate: Bool
}

struct Candidate {
    var favourite: Bool?
    let files: [Media]
    let hashes: [String]
    let date: Date?
    let edited: Bool
    let label: String
    let usesManifestDate: Bool
    var identity: String { hashes.joined(separator: ":") }
    var kind: String { files.count == 2 ? "Live Photo" : files[0].video ? "Video" : "Photo" }

    init(_ parts: [Staged], edited: Bool, group: String) throws {
        guard let first = parts.first, parts.count <= 2 else { throw SyncError.pair }
        if parts.count == 2 {
            guard !first.file.video, parts[1].file.video, let id = first.signature.pairingID,
                  id == parts[1].signature.pairingID else { throw SyncError.pair }
        }
        let capture = parts.compactMap(\.signature.capture).first
        self.init(files: parts.map(\.file), hashes: parts.map(\.signature.hash), capture: capture,
                  edited: edited, group: group)
    }

    fileprivate init(files: [Media], hashes: [String], capture: Date?, edited: Bool, group: String) {
        self.files = files
        self.hashes = hashes
        usesManifestDate = capture == nil
        date = capture ?? files.first?.record?.fileDate
        self.edited = edited
        label = "\(group) • \(files.map(\.name).joined(separator: " + "))" + (edited ? " (render)" : "")
    }
}

struct LibraryIndex {
    var shared = Set<String>()
    var favourites = Set<String>()
    var cursor: Data?
    var resources = [String: OriginalEvidence]()
    var baseline = [String: OriginalEvidence]()
    var reused = 0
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

struct OriginalEvidence: Codable, Equatable, Sendable {
    let kind: String
    let hashes: [String]
    let alternates: [String]
    var valid: Bool {
        hashes.count == (kind == "Live Photo" ? 2 : 1) &&
            (hashes + alternates).allSatisfy { Data(base64Encoded: $0)?.count == 32 }
    }
}

struct AssetChanges {
    var inserted = Set<String>()
    var deleted = Set<String>()
    var updated = Set<String>()
    var repeats = Set<String>()

    mutating func recordUpdates(_ ids: Set<String>) {
        repeats.formUnion(updated.intersection(ids))
        updated.formUnion(ids)
    }

    func verify(own: Set<String>, baseline: [String: OriginalEvidence],
                reread: (String) async throws -> OriginalEvidence?) async throws {
        guard deleted.isEmpty, inserted.isSubset(of: own) else { throw SyncError.outsideChange }
        let status = ImportStatus.current
        if !updated.isEmpty {
            status?.scheduleChecks(updated.count)
            Diagnostics.current?.update { $0.rechecksScheduled += updated.count; $0.recheckPasses += 1 }
        }
        for id in updated {
            try Task.checkCancellation()
            guard let expected = baseline[id], try await reread(id) == expected else {
                throw SyncError.originalChanged
            }
            status?.verifiedAsset()
            Diagnostics.current?.update { $0.rechecksCompleted += 1 }
        }
    }

    // Changes may arrive while reading originals. Advance only after a clean pass.
    static func validatedCursor<Cursor>(from initial: Cursor, own: Set<String>,
                                        baseline: [String: OriginalEvidence],
                                        fetch: (Cursor) throws -> (Cursor, AssetChanges),
                                        reread: (String) async throws -> OriginalEvidence?) async throws -> Cursor {
        var start = initial
        for pass in 0..<4 {
            try Task.checkCancellation()
            let (next, changes) = try fetch(start)
            // The final pass must be clean; a reread here could never authorize a write.
            if pass == 3 && !changes.updated.isEmpty { throw SyncError.busyLibrary }
            try await changes.verify(own: own, baseline: baseline, reread: reread)
            if changes.updated.isEmpty { return next }
            start = next
        }
        throw SyncError.busyLibrary
    }
}

enum ComponentCheck: Equatable, Sendable {
    case full(String)
    case prefix(String)
}

struct PrefixProbe {
    static let size = 64 * 1024
    private var buffer = Data()
    private var decided = false

    mutating func exclude(_ chunk: Data, against prefixes: Set<String>) -> ComponentCheck? {
        guard !decided else { return nil }
        buffer.append(chunk.prefix(Self.size - buffer.count))
        guard buffer.count == Self.size else { return nil }
        decided = true
        let digest = fingerprint(buffer)
        return prefixes.contains(digest) ? nil : .prefix(digest)
    }

    static func staged(_ parts: [Staged]) throws -> Set<String> {
        var prefixes = Set<String>()
        for part in parts {
            try Task.checkCancellation()
            let handle = try FileHandle(forReadingFrom: part.url)
            defer { try? handle.close() }
            var data = Data()
            while data.count < size, let bytes = try handle.read(upToCount: size - data.count), !bytes.isEmpty {
                data.append(bytes)
            }
            guard let length = part.file.record?.size, length > 0,
                  data.count == min(Int64(size), length) else { throw SyncError.sourceChanged }
            if data.count == size { prefixes.insert(fingerprint(data)) }
        }
        return prefixes
    }
}

struct ComponentStream {
    private var probe = PrefixProbe()
    private var hash = SHA256()
    private var received = false
    private var excluded: ComponentCheck?

    mutating func receive(_ chunk: Data, against prefixes: Set<String>?) -> ComponentCheck? {
        if let excluded { return excluded }
        guard !chunk.isEmpty else { return nil }
        if let prefixes, let mismatch = probe.exclude(chunk, against: prefixes) {
            excluded = mismatch
            return mismatch
        }
        hash.update(data: chunk)
        received = true
        return nil
    }

    func finish(success: Bool) -> ComponentCheck? {
        if let excluded { return excluded }
        guard success, received else { return nil }
        return .full(Data(hash.finalize()).base64EncodedString())
    }
}

// Persistent history is authoritative for membership. Live observations are
// one-use positive evidence only; a gap cannot be filled by a late callback.
struct BatchChanges {
    static let limit = 64
    private var uncertain = Set<String>()
    private(set) var metadataChecks = 0
    private(set) var targeted = Set<String>()

    mutating func classify(_ changes: AssetChanges, own: Set<String>, baseline: [String: OriginalEvidence],
                           metadataOnly: Set<String>) throws -> AssetChanges {
        guard changes.deleted.isEmpty, changes.inserted.isSubset(of: own) else { throw SyncError.outsideChange }
        var result = changes
        uncertain.formUnion(changes.repeats)
        for id in changes.updated {
            try Task.checkCancellation()
            guard let prior = baseline[id] else { throw SyncError.originalChanged }
            if metadataOnly.contains(id), prior.valid, !uncertain.contains(id) {
                result.updated.remove(id)
                metadataChecks += 1
            } else {
                uncertain.insert(id)
                targeted.insert(id)
            }
        }
        Diagnostics.current?.update {
            var counts = $0.changes ?? .init()
            counts.metadataOnly += changes.updated.count - result.updated.count
            counts.peakUnclassified = max(counts.peakUnclassified, result.updated.count)
            $0.changes = counts
        }
        guard result.updated.count <= Self.limit else { throw SyncError.bulkChange }
        return result
    }

    func report(final: AssetChanges, own: Set<String>) throws -> String? {
        guard final.deleted.isEmpty, final.inserted.isSubset(of: own) else { throw SyncError.outsideChange }
        let unresolved = targeted.union(final.updated).count
        Diagnostics.current?.update { $0.changes?.unresolvedAtEnd = unresolved }
        if unresolved == 0 {
            return metadataChecks == 0 ? nil : "\(metadataChecks) metadata-only updates checked without reading media."
        }
        return "\(unresolved) updated Photos assets were not fully reverified. Check Photos and preflight again."
    }
}

// In-memory overlay only. A prefix excludes a candidate, never proves identity.
struct CandidateChecks {
    private var byPrefix = [String: Set<String>]()
    private var deferred = [String: Set<String>]()
    private var verified = Set<String>()

    mutating func validate<Cursor>(from initial: Cursor, own: Set<String>, baseline: [String: OriginalEvidence],
                                   hashes: Set<String>, staged: () throws -> Set<String>,
                                   fetch: (Cursor) throws -> (Cursor, AssetChanges),
                                   read: (String, Set<String>) async throws -> [ComponentCheck]) async throws -> Cursor {
        var cursor = initial
        var prefixes: Set<String>?
        for pass in 0..<4 {
            try Task.checkCancellation()
            let (next, changes) = try fetch(cursor)
            guard changes.deleted.isEmpty, changes.inserted.isSubset(of: own) else { throw SyncError.outsideChange }
            guard verified.isDisjoint(with: hashes) else { throw SyncError.overlap }
            var ids = changes.updated
            if pass == 0 && !deferred.isEmpty {
                let keys = try staged()
                prefixes = keys
                for key in keys { ids.formUnion(byPrefix[key] ?? []) }
            }
            if ids.isEmpty { return next }
            guard pass < 3 else { throw SyncError.busyLibrary }
            let keys = try prefixes ?? staged()
            prefixes = keys
            ImportStatus.current?.scheduleChecks(ids.count)
            Diagnostics.current?.update { $0.rechecksScheduled += ids.count; $0.recheckPasses += 1 }
            for id in ids {
                try Task.checkCancellation()
                guard let expected = baseline[id] else { throw SyncError.originalChanged }
                let results = try await read(id, keys)
                try Task.checkCancellation()
                guard results.count == expected.hashes.count + expected.alternates.count else {
                    throw SyncError.originalChanged
                }
                for key in deferred.removeValue(forKey: id) ?? [] {
                    byPrefix[key]?.remove(id)
                    if byPrefix[key]?.isEmpty == true { byPrefix[key] = nil }
                }
                for result in results {
                    switch result {
                    case .full(let hash):
                        guard !hashes.contains(hash) else { throw SyncError.overlap }
                        verified.insert(hash)
                    case .prefix(let key):
                        guard !keys.contains(key) else { throw SyncError.originalChanged }
                        deferred[id, default: []].insert(key)
                        byPrefix[key, default: []].insert(id)
                    }
                }
                ImportStatus.current?.verifiedAsset()
                Diagnostics.current?.update { $0.rechecksCompleted += 1 }
            }
            cursor = next
        }
        throw SyncError.busyLibrary
    }
}

protocol PhotoStore: AnyObject {
    func beginQuick(cursor: Data) throws -> Bool
    func checkQuickScope() throws
    func verifyFavourite(_ match: FavouriteMatch) async throws -> Bool
    func markFavourites(_ matches: [FavouriteMatch]) async throws
    func authorize() async throws
    func index(previous: ScanCache, progress: ProgressUpdate) async throws -> LibraryIndex
    func validate() async throws
    func validateCandidate(_ parts: [Staged]) async throws
    func reconcile() throws -> String?
    func insert(_ candidate: Candidate, resources: [Staged]) async throws -> String
}

struct FavouriteMatch {
    let asset: String
    let candidate: Candidate
    var expected: OriginalEvidence {
        OriginalEvidence(kind: candidate.kind, hashes: candidate.hashes, alternates: [])
    }
}

enum ImportMode: String, Encodable {
    case quick = "Quick"
    case deep = "Deep"

    static let warning = "Quick checks local records only. Untracked items already in Photos may be duplicated. Removed items may still be recorded and skipped."
}

struct SyncPlan {
    var mode = ImportMode.deep
    var inspections = [Inspection]()
    var favouriteStatus = ""
    var matches = [FavouriteMatch]()
    var alreadyFavourite = 0
    var skippedFavourites = 0
    var unknown = 0

    mutating func add(_ inspection: Inspection, code: DiagnosticCode) {
        Diagnostics.current?.issue(code)
        issues.append(inspection.issue)
        inspections.append(inspection)
    }
    var reusedSources = 0
    var reusedResources = 0
    var ready = [Candidate]()
    var issues = [String]()
    var existing = 0
    var repeated = 0
    var unavailable = 0
    var albumExists = false
    var bytes: Int64 = 0
    var breakdown: String {
        let live = ready.filter { $0.files.count == 2 }.count
        let videos = ready.filter { $0.kind == "Video" }.count
        return "\(ready.count - live - videos) photos, \(videos) videos, \(live) Live Photos, including \(ready.filter(\.edited).count) renders."
    }
}

struct SyncResult {
    var inspections = [Inspection]()
    var verified = 0
    var failed = [String]()
    var stopped: String?
    var requested: Int
    var reconciliation: String?
    var text: String {
        let remaining = requested - verified - failed.count
        return "\(verified) of \(requested) verified • \(failed.count) failed/unconfirmed • \(remaining) not attempted. " +
            (stopped ?? "") + (verified < requested ? " Review issues and preflight again to resume." : "") +
            (reconciliation.map { " " + $0 } ?? "")
    }
}

final class SyncSession {
    let store: PhotoStore
    let ledger: Ledger
    let stage: StageMedia
    let version: SourceVersion
    private var active = false
    private var mode = ImportMode.deep
    private var generation: UUID?
    private var planned = [Candidate]()
    private var favourites = [FavouriteMatch]()

    init(store: PhotoStore, ledger: Ledger, stage: @escaping StageMedia,
         version: @escaping SourceVersion = { _, _ in nil }) {
        self.store = store
        self.ledger = ledger
        self.stage = stage
        self.version = version
    }

    func preflight(_ items: [Item], edits: Bool, unsupported: [String] = [], mode: ImportMode = .deep,
                   unsupportedMedia: [String: [Media]] = [:], metadata: () throws -> Favourites = { Favourites() },
                   progress: ProgressUpdate) async throws -> SyncPlan {
        active = false
        let previous = mode == .deep ? ScanCache() : try ledger.snapshot()
        return try await compare(items, edits: edits, previous: previous, mode: mode, unsupported: unsupported,
                                 unsupportedMedia: unsupportedMedia, metadata: metadata, progress: progress)
    }

    func compare(_ items: [Item], edits: Bool, previous: ScanCache, mode: ImportMode,
                 unsupported: [String] = [], unsupportedMedia: [String: [Media]] = [:],
                 metadata: () throws -> Favourites = { Favourites() }, progress: ProgressUpdate) async throws -> SyncPlan {
        active = false
        self.mode = mode
        let diagnostics = Diagnostics.current
        diagnostics?.enter(.authorization)
        try await store.authorize()
        try Task.checkCancellation()
        let index: LibraryIndex
        var records: QuickRecords?
        var next: ScanCache
        if mode == .quick {
            diagnostics?.enter(.localRecords)
            await progress("Checking local records", 0, 1)
            guard let cursor = previous.cursor, !cursor.isEmpty, let baseline = previous.quick else {
                throw SyncError.needsDeep
            }
            records = try ledger.records(baseline)
            let exists = try store.beginQuick(cursor: cursor)
            index = LibraryIndex(unreadable: baseline.unreadable, albumExists: exists)
            next = previous
        } else {
            diagnostics?.enter(.libraryIndex)
            index = try await store.index(previous: previous, progress: progress)
            diagnostics?.update { $0.indexedAssets = index.assets.count; $0.cacheHitsPhotos = index.reused }
            next = ScanCache(resources: index.resources, cursor: index.cursor)
        }
        var held = Set<String>()
        var plan = SyncPlan(mode: mode)
        diagnostics?.enter(.backupCheck)
        defer {
            diagnostics?.update {
                $0.cacheHitsBackup = plan.reusedSources
                $0.unavailable = plan.unavailable
                $0.ready = plan.ready.count
                $0.recordedOrPresent = plan.existing
                $0.repeatedInBackup = plan.repeated
            }
        }
        let flags = try metadata()
        plan.favouriteStatus = flags.status
        var reviewed = Set<String>()
        plan.reusedResources = index.reused
        plan.albumExists = index.albumExists
        plan.unavailable = index.unreadable
        for path in Set(unsupported).sorted() {
            plan.add(Inspection("\(path): unsupported entry", files: unsupportedMedia[path] ?? []), code: .unsupportedEntry)
        }
        var seen = Set<String>()
        var components = Set<String>()
        var clock = ScanProgress()
        if clock.due(0, items.count) { await progress("Checking backup", 0, items.count) }
        for (i, item) in items.enumerated() {
            try Task.checkCancellation()
            if item.missing { plan.add(Inspection("\(item.id): edit instructions only; no render"), code: .missingRender) }
            if item.originals.isEmpty { plan.add(Inspection("\(item.id): no original listed"), code: .missingOriginal) }
            for (files, edited) in Self.groups(item.originals, edited: false) +
                (edits ? Self.groups(item.edits, edited: true) : []) {
                let label = "\(item.id) \(files.map(\.name).joined(separator: ", "))"
                do {
                    guard files.count <= 2 else { throw SyncError.pair }
                    let ordered = files.sorted { !$0.video && $1.video }
                    let key = version(ordered, edited)
                    var cached: Candidate?
                    if let key, let saved = previous.sources[key], saved.hashes.count == ordered.count {
                        let identity = saved.hashes.joined(separator: ":")
                        if let records {
                            guard saved.hashes.allSatisfy({ Data(base64Encoded: $0)?.count == 32 }) else {
                                throw SyncError.needsDeep
                            }
                            if records.known.contains(identity) || !records.blocked.isDisjoint(with: saved.hashes) {
                                plan.reusedSources += 1
                                guard records.blocked.isDisjoint(with: saved.hashes) else { throw SyncError.pending }
                                plan.existing += 1
                                continue
                            }
                        }
                        // Reconstruct a matched identity for review; never change its stored date evidence.
                        let existing = index.exact[identity].map(index.assets.contains) == true
                        let canRebuild = saved.usesManifestDate && index.unreadable == 0 &&
                            index.components.isDisjoint(with: saved.hashes)
                        if try records == nil && (existing || (canRebuild && ledger.lookup(identity) == nil)) {
                            cached = Candidate(files: ordered, hashes: saved.hashes, capture: nil,
                                               edited: edited, group: item.id)
                            plan.reusedSources += 1
                        }
                    }
                    var candidate: Candidate
                    if let cached { candidate = cached }
                    else {
                        candidate = try await ledger.withFiles(ordered, stage: stage) {
                            try Candidate($0, edited: edited, group: item.id)
                        }
                    }
                    let identity = candidate.identity
                    if !edited {
                        candidate.favourite = flags.flag(ordered)
                        if candidate.favourite == nil { plan.unknown += 1 }
                    }
                    if let key {
                        guard cached != nil || version(ordered, edited) == key else { throw SyncError.sourceChanged }
                        next.sources[key] = cached != nil ? previous.sources[key] :
                            SourceIdentity(hashes: candidate.hashes, usesManifestDate: candidate.usesManifestDate)
                    }
                    if let records {
                        guard records.blocked.isDisjoint(with: candidate.hashes) else { throw SyncError.pending }
                        if records.known.contains(identity) {
                            plan.existing += 1
                            continue
                        }
                        guard !records.held.contains(identity), records.components.isDisjoint(with: candidate.hashes)
                        else { throw SyncError.uncertain }
                    } else if let match = index.exact[identity], index.assets.contains(match) {
                        plan.existing += 1
                        if candidate.favourite == true, reviewed.insert(identity).inserted {
                            let target = FavouriteMatch(asset: match, candidate: candidate)
                            let receipt = try ledger.lookup(identity)
                            if index.baseline[match] != target.expected || !target.expected.valid ||
                                !index.shared.isDisjoint(with: candidate.hashes) ||
                                ordered.contains(where: { index.unavailable.contains($0.name.lowercased()) }) ||
                                candidate.date.map({ index.unavailableDates.contains(Int($0.timeIntervalSince1970)) }) == true ||
                                (receipt != nil && receipt != match) {
                                plan.skippedFavourites += 1
                            } else if index.favourites.contains(match) { plan.alreadyFavourite += 1 }
                            else { plan.matches.append(target) }
                        }
                        continue
                    }
                    if let previous = try ledger.lookup(identity) {
                        throw index.assets.contains(previous) ? SyncError.inaccessible : SyncError.pending
                    }
                    if index.uncertain(candidate) {
                        held.insert(identity)
                        throw SyncError.uncertain
                    }
                    if !seen.insert(identity).inserted {
                        if candidate.favourite == true,
                           let position = plan.ready.firstIndex(where: { $0.identity == identity && !$0.edited }) {
                            plan.ready[position].favourite = true
                        }
                        plan.repeated += 1
                        continue
                    }
                    guard components.isDisjoint(with: candidate.hashes) else { throw SyncError.uncertain }
                    components.formUnion(candidate.hashes)
                    plan.ready.append(candidate)
                    plan.bytes += files.compactMap(\.record?.size).reduce(0, +)
                } catch is CancellationError { throw CancellationError() }
                catch SyncError.storage { throw SyncError.storage }
                catch SyncError.needsDeep { throw SyncError.needsDeep }
                catch { plan.add(Inspection(label: label, files: files, error: error), code: DiagnosticCode(error)) }
            }
            if clock.due(i + 1, items.count) {
                await progress("Checking backup (\(plan.reusedSources) cached)", i + 1, items.count)
            }
        }
        try Task.checkCancellation()
        diagnostics?.enter(.validation)
        if mode == .quick { try store.checkQuickScope() }
        else {
            try await store.validate()
            next.quick = QuickBaseline(index: index, held: held)
        }
        diagnostics?.enter(.cacheSave)
        await progress("Saving verified comparisons", 1, 1)
        try ledger.publish(next)
        try Task.checkCancellation()
        planned = plan.ready
        generation = next.quick?.generation
        favourites = plan.matches
        active = true
        return plan
    }

    func confirmFavourites(progress: ProgressUpdate) async throws -> String {
        guard active, !favourites.isEmpty else { throw SyncError.changed }
        active = false
        var verified = [FavouriteMatch]()
        var skipped = [String]()
        Diagnostics.current?.enter(.favouriteVerification)
        Diagnostics.current?.update { $0.requested = favourites.count }
        for (i, match) in favourites.enumerated() {
            try Task.checkCancellation()
            await progress("Verifying favourites", i + 1, favourites.count)
            let candidate = match.candidate
            do {
                try await ledger.withFiles(candidate.files, stage: stage) { parts in
                    let current = try Candidate(parts, edited: false, group: "")
                    guard current.hashes == candidate.hashes else { throw SyncError.sourceChanged }
                }
                if try await store.verifyFavourite(match) { verified.append(match) }
                else { skipped.append("\(candidate.label): unavailable, changed or already marked.") }
            } catch is CancellationError { throw CancellationError() }
            catch SyncError.storage { throw SyncError.storage }
            catch SyncError.denied { throw SyncError.denied }
            catch {
                Diagnostics.current?.issue(DiagnosticCode(error))
                skipped.append("\(candidate.label): \(reason(error))")
            }
        }
        try Task.checkCancellation()
        if !verified.isEmpty {
            await progress("Saving favourites in Photos", 0, verified.count)
            try Task.checkCancellation()
            Diagnostics.current?.enter(.favouriteWrite)
            try await store.markFavourites(verified)
        }
        Diagnostics.current?.update { $0.verified = verified.count; $0.skipped = skipped.count }
        return (["\(verified.count) favourites verified • \(skipped.count) skipped. Preflight again before importing."] + skipped)
            .joined(separator: "\n")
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
        let diagnostics = Diagnostics.current
        func stop(_ error: Error) {
            diagnostics?.stop(error)
            result.stopped = reason(error)
        }
        guard active else { stop(SyncError.changed); return result }
        active = false
        if mode == .quick {
            do { try store.checkQuickScope() }
            catch { stop(error); return result }
        }
        for (i, candidate) in batch.enumerated() {
            if Task.isCancelled { stop(CancellationError()); break }
            let status = ImportStatus.current
            diagnostics?.begin(i + 1)
            defer { diagnostics?.endItem() }
            status?.begin(candidate.files.map(\.name).joined(separator: " + "))
            await progress("Importing", i + 1, batch.count)
            var staging = true
            var submitted = false
            do {
                try await ledger.withFiles(candidate.files, stage: stage) { parts in
                    staging = false
                    try Task.checkCancellation()
                    status?.phase("Verifying backup contents", diagnostic: .sourceVerification)
                    let checked = try Candidate(parts, edited: candidate.edited, group: "")
                    guard checked.hashes == candidate.hashes, checked.date == candidate.date else {
                        throw SyncError.sourceChanged
                    }
                    if mode == .deep {
                        status?.phase("Checking Photos for changes", diagnostic: .recheck)
                        try await store.validateCandidate(parts)
                    }
                    try Task.checkCancellation()
                    // Separate durable intent from commit. Only a definite rejection
                    // permits an automatic retry after a fresh preflight.
                    status?.phase("Recording import intent", diagnostic: .intent)
                    try ledger.save(candidate.identity, asset: "")
                    if Task.isCancelled {
                        try ledger.rejected(candidate.identity)
                        throw CancellationError()
                    }
                    let asset: String
                    submitted = true
                    status?.phase("Waiting for Photos", writing: true, diagnostic: .submission)
                    // Parent cancellation stops the next item, never an in-flight
                    // transaction. Keep the ledger lock and staged files until it returns.
                    do {
                        asset = try await Task { [store] in
                            try await store.insert(candidate, resources: parts)
                        }.value
                    }
                    catch SyncError.rejected {
                        try ledger.rejected(candidate.identity)
                        throw SyncError.rejected
                    }
                    catch is CancellationError { throw SyncError.unverified }
                    status?.phase("Saving verified receipt", writing: true, diagnostic: .receipt)
                    try ledger.save(candidate.identity, asset: asset, generation: generation)
                }
                result.verified += 1
            } catch is CancellationError { stop(CancellationError()); break }
            catch {
                diagnostics?.issue(DiagnosticCode(error))
                result.failed.append("\(candidate.label): \(reason(error))")
                result.inspections.append(Inspection(label: candidate.label,
                                                     files: staging || (error as? SyncError) == .rejected ? candidate.files : [],
                                                     error: error))
                let issue = error as? SyncError
                let localFailure = staging && (issue == .metadataTimeout || issue == .format)
                if !localFailure && !(submitted && issue == .rejected) {
                    stop(error)
                    break
                }
            }
        }
        if !Task.isCancelled {
            diagnostics?.enter(.reconciliation)
            ImportStatus.current?.phase("Reconciling Photos changes")
            do {
                if mode == .quick { try store.checkQuickScope() }
                else { result.reconciliation = try store.reconcile() }
            }
            catch {
                diagnostics?.update { $0.reconciliationError = DiagnosticCode(error) }
                result.reconciliation = "Final Photos check incomplete. " + reason(error)
            }
        } else {
            diagnostics?.update { $0.reconciliationError = .cancelled }
            result.reconciliation = "Final Photos check cancelled. Preflight again."
        }
        return result
    }
}
