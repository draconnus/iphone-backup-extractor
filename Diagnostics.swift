import Foundation

enum DiagnosticCode: String, Encodable {
    case cancelled, other, unsupportedEntry, missingRender, missingOriginal
    case needsDeep, denied, album, changed, sourceChanged, history, outsideChange, originalChanged
    case overlap, busyLibrary, bulkChange, pending, inaccessible, large, storage, busy, format
    case metadataTimeout, resourceTimeout, pair, uncertain, rejected, unverified, favouriteWrite
    case backupFormat, unlock, db, file, metadata, integrity, destination, write

    init(_ error: Error) {
        if error is CancellationError { self = .cancelled }
        else if let sync = error as? SyncError {
            self = Self(rawValue: String(describing: sync)) ?? .other
        } else if let backup = error as? Problem {
            self = backup == .format ? .backupFormat : Self(rawValue: String(describing: backup)) ?? .other
        } else { self = .other }
    }
}

enum DiagnosticPhase: String, Encodable {
    case setup, authorization, localRecords, libraryIndex, backupCheck, validation, cacheSave
    case preparing, decrypt, metadata, sourceVerification, recheck, intent, submission
    case destination, commit, membership, receipt, reconciliation, favouriteVerification, favouriteWrite
}

// Only this value is serialized. Never encode a plan, UI snapshot, Error or log.
struct DiagnosticReport: Encodable {
    enum Operation: String, Encodable { case preflight, importing, favourites }
    enum Outcome: String, Encodable { case completed, completedWithIssues, stopped, cancelled, error }
    struct Item: Encodable {
        let ordinal: Int
        let elapsedMs: Double
        let slowestPhase: DiagnosticPhase
        let slowestPhaseMs: Double
    }
    struct Changes: Encodable {
        var historyBatches = 0, inserted = 0, deleted = 0, updated = 0, repeated = 0
        var metadataOnly = 0, peakUnclassified = 0
        var unresolvedAtEnd: Int?
    }
    struct Metrics: Encodable {
        fileprivate(set) var phaseMs = [String: Double]()
        var cumulativeStagedBytes: Int64 = 0
        var cumulativePhotosBytesDelivered: Int64 = 0
        var resourceRequests = 0, rechecksScheduled = 0, rechecksCompleted = 0, recheckPasses = 0
        fileprivate(set) var issuesByReason = [String: Int]()
        var changes: Changes?
        var slowestItems = [Item]()
        var indexedAssets: Int?
        var cacheHitsPhotos: Int?
        var cacheHitsBackup: Int?
        var unavailable: Int?
        var ready: Int?
        var recordedOrPresent: Int?
        var repeatedInBackup: Int?
        var requested: Int?
        var verified: Int?
        var failedOrUnconfirmed: Int?
        var unattempted: Int?
        var skipped: Int?
        var stopCode: DiagnosticCode?
        var stoppedDuring: DiagnosticPhase?
        var reconciliationError: DiagnosticCode?
        var lastPhase: DiagnosticPhase?
    }

    let schemaVersion = 1
    let metricConvention = "Omitted = unavailable or not applicable. Zero = none observed. Bytes are cumulative work, including repeats, not file sizes."
    let appVersion = DiagnosticReport.version("CFBundleShortVersionString")
    let build = DiagnosticReport.version("CFBundleVersion")
    let macOS: String = {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }()
    let mode: ImportMode
    let operation: Operation
    let outcome: Outcome
    let unclassifiedUpdateLimit = BatchChanges.limit
    let readIdleTimeoutSeconds = readIdleSeconds
    let preflight: Metrics
    let action: Metrics?

    private static func version(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              value.range(of: #"^[0-9]+(\.[0-9]+)*$"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

let readIdleSeconds = 60

final class Diagnostics: @unchecked Sendable {
    @TaskLocal static var current: Diagnostics?
    private let lock = NSLock()
    private var metrics = DiagnosticReport.Metrics()
    private var phase: DiagnosticPhase = .setup
    private var since = ContinuousClock.now
    private var item: (ordinal: Int, start: ContinuousClock.Instant)?
    private var longest: (DiagnosticPhase, Double) = (.preparing, 0)

    func update(_ body: (inout DiagnosticReport.Metrics) -> Void) {
        lock.withLock { body(&metrics) }
    }

    func issue(_ code: DiagnosticCode) {
        update { $0.issuesByReason[code.rawValue, default: 0] += 1 }
    }

    func stop(_ error: Error) {
        lock.withLock {
            metrics.stopCode = DiagnosticCode(error)
            metrics.stoppedDuring = phase
        }
    }

    private func ms(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    private func closePhase(_ now: ContinuousClock.Instant) {
        let elapsed = ms(now - since)
        metrics.phaseMs[phase.rawValue, default: 0] += elapsed
        if item != nil && elapsed > longest.1 { longest = (phase, elapsed) }
        since = now
    }

    func enter(_ next: DiagnosticPhase) {
        lock.withLock {
            closePhase(.now)
            phase = next
        }
    }

    func begin(_ ordinal: Int) {
        lock.withLock {
            closePhase(.now)
            phase = .preparing
            item = (ordinal, since)
            longest = (.preparing, 0)
        }
    }

    func endItem() {
        lock.withLock {
            guard let item else { return }
            closePhase(.now)
            self.item = nil
            let elapsed = ms(since - item.start)
            if metrics.slowestItems.count == 5, let last = metrics.slowestItems.last, last.elapsedMs >= elapsed { return }
            metrics.slowestItems.append(.init(ordinal: item.ordinal, elapsedMs: elapsed,
                                              slowestPhase: longest.0, slowestPhaseMs: longest.1))
            metrics.slowestItems.sort { $0.elapsedMs > $1.elapsedMs }
            if metrics.slowestItems.count > 5 { metrics.slowestItems.removeLast() }
        }
    }

    func history(_ delta: AssetChanges) {
        update {
            var changes = $0.changes ?? .init()
            changes.historyBatches += 1
            changes.updated += delta.updated.count
            changes.inserted += delta.inserted.count
            changes.deleted += delta.deleted.count
            changes.repeated += delta.repeats.count
            $0.changes = changes
        }
    }

    func finish(mode: ImportMode, operation: DiagnosticReport.Operation, prior: DiagnosticReport? = nil,
                error: Error? = nil, result: SyncResult? = nil) -> DiagnosticReport {
        let values = lock.withLock {
            closePhase(.now)
            metrics.lastPhase = phase
            if let error { metrics.stopCode = DiagnosticCode(error); metrics.stoppedDuring = phase }
            if let result {
                metrics.requested = result.requested
                metrics.verified = result.verified
                metrics.failedOrUnconfirmed = result.failed.count
                metrics.unattempted = result.requested - result.verified - result.failed.count
            }
            return metrics
        }
        let outcome: DiagnosticReport.Outcome
        if values.stopCode == .cancelled || values.reconciliationError == .cancelled { outcome = .cancelled }
        else if error != nil { outcome = .error }
        else if values.stopCode != nil { outcome = .stopped }
        else if values.reconciliationError != nil || !values.issuesByReason.isEmpty || (values.failedOrUnconfirmed ?? 0) > 0 ||
                    (values.changes?.unresolvedAtEnd ?? 0) > 0 || (values.skipped ?? 0) > 0 { outcome = .completedWithIssues }
        else { outcome = .completed }
        return DiagnosticReport(mode: mode, operation: operation, outcome: outcome,
                                preflight: prior?.preflight ?? values, action: operation == .preflight ? nil : values)
    }
}
