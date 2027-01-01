import Foundation
import SwiftUI

enum HiddenStage: String {
    case manifest, openingHistory, catalogue, records, authorization, scope, matching, originals
    case selection, source, revalidation, submission

    func diagnostic(_ error: Error) -> String {
        let reason: String
        switch error {
        case let issue as CatalogueDigestError: reason = issue.summary
        case let issue as CatalogueLengthError: reason = issue.summary
        case let issue as CatalogueError: reason = issue.rawValue
        case let issue as HiddenError: reason = issue.rawValue
        case is CocoaError: reason = "systemFileError"
        default: reason = DiagnosticCode(error).rawValue
        }
        return "Hidden items • Stage: \(rawValue)\nReason: \(reason)"
    }
}

enum HiddenError: String, Error {
    case scope = "No usable import records for this System Photo Library. No library scan was started."
    case changed = "The library or a reviewed item changed. Check again."
    case write = "Photos could not confirm the last batch. Check Photos before retrying."

    static func message(_ error: Error) -> String {
        if error is CancellationError { return "Cancelled." }
        if let issue = error as? CatalogueLengthError { return issue.reason.rawValue }
        if let issue = error as? CatalogueError { return issue.rawValue }
        if let issue = error as? CatalogueDigestError { return issue.message }
        if let issue = error as? HiddenError { return issue.rawValue }
        if let issue = error as? SyncError {
            if issue == .denied { return "Full Photos access is required to check hidden status." }
            if issue == .needsDeep { return HiddenError.scope.rawValue }
            return issue.rawValue
        }
        if error is Problem { return "Backup read failed. Check the local copy and permissions." }
        return "Unexpected error. Copy the diagnostic below."
    }
}

struct HiddenTarget {
    let id: String
    let evidence: OriginalEvidence
    let render: Bool
    let files: [Media]
    let sourceLabel: String
    let rowID = UUID()
}

struct HiddenSuggestion: Identifiable {
    let id: UUID
    let label: String
}

enum HiddenGap: String, CaseIterable {
    case cache = "Missing or invalid local cache. Check the Mac account used for import."
    case baseline = "No Deep baseline. Check local import history."
    case cursor = "No saved Photos library token. Check import history."
    case history = "Inconsistent receipts. Check local import history."
    case scope = "Library changed or history expired. Check the System Photo Library."
    case permission = "Allow Full Access in Privacy & Security > Photos."
    case mapping = "Ambiguous backup mapping or incomplete pair. Review separately."
    case digest = "Invalid media record or supplied digest. Check the backup."
    case file = "Backup file missing or inaccessible. Check the local copy."
    case integrity = "Backup length or supplied digest mismatch. Use an intact copy."
    case source = "Backup media verification failed. Check the local copy."
    case pending = "Pending or overlapping receipt. Check the previous import."
    case unscoped = "Receipt not bound to this library. Check the original Mac library."
    case noReceipt = "No scoped candidate for this content. Check the original import records."
    case ambiguous = "Shared content or ambiguous match. Review separately."
    case missing = "Recorded Photos item inaccessible. Check deletions and unlock Hidden."
    case locked = "Photos item not editable. Check library access."
    case resource = "Original unavailable. Check local availability in Photos."
    case timeout = "Original read timed out. Retry when Photos is responsive."
    case changed = "Originals or alternates differ. Review the item in Photos."
}

enum HiddenState: Equatable { case visible, hidden, unavailable(HiddenGap) }

protocol HiddenStore: AnyObject {
    func authorize() async throws
    func hiddenScope(_ cursor: Data) throws
    func hiddenState(_ target: HiddenTarget) async throws -> HiddenState
    func hide(_ targets: [HiddenTarget]) async throws -> Int
}

struct HiddenReview {
    let id = UUID()
    var recovery = false
    var absentMedia = 0
    var suggestions: [HiddenSuggestion]?
    var unavailableRows = [String]()
    var gaps = [HiddenGap: Int]()
    var global: HiddenGap?
    var hits = 0, misses = 0, lookups = 0
    var diagnostic: String? {
        guard !gaps.isEmpty || global != nil || absentMedia > 0 else { return nil }
        var lines = ["Hidden items • Stage: \(global == .scope ? "scope" : global == nil ? "matching" : "records")",
                     text, "Source cache hits: \(hits) • misses: \(misses) • Photos lookups: \(lookups)"]
        if absentMedia > 0 { lines.append("Full SHA-256 checks without stored media digests: \(absentMedia)") }
        if let global { lines.append("Global blocker (\(unavailable) candidates): \(global.rawValue)") }
        else if !gaps.isEmpty { lines.append("Per-item checks:") }
        for gap in HiddenGap.allCases {
            if let count = gaps[gap] { lines.append("\(count) • \(gap.rawValue)") }
        }
        return lines.joined(separator: "\n")
    }
    var rows = 0, unknown = 0, unmatched = 0, unavailable = 0, already = 0, ready = 0, renders = 0
    var text: String {
        "\(rows) hidden backup rows • \(unknown) unknown flags\n\(ready) visible matches, including \(renders) renders • \(already) already hidden\n\(unmatched) unmatched or ambiguous • \(unavailable) unavailable or unverifiable"
    }
    var outcome: String {
        if let global { return "Matching blocked. \(global.rawValue)" }
        if recovery { return "Recovery • \(ready) exact visible matches. Flags are unverified and may be stale." }
        if absentMedia > 0 { return "Review required • \(ready) exact visible matches. Missing source digests." }
        if suggestions != nil { return "CAT07A • Unverified suggestions: \(ready) exact visible matches. Nothing changed." }
        if ready > 0 { return "Check complete. \(ready) visible matches ready for review." }
        if rows == 0 { return "Check complete. No confirmed hidden items in this backup." }
        if unmatched == 0 && unavailable == 0 { return "Check complete. All verified matches are already hidden." }
        return "Check complete. No eligible visible matches. Nothing was changed."
    }
}

final class HiddenSession {
    private(set) var stageReached = HiddenStage.catalogue
    private(set) var failureDiagnostic: String?
    private(set) var candidateCount = 0
    private let ledger: Ledger
    private let store: HiddenStore
    private let stage: StageMedia
    private let version: SourceVersion
    private var targets = [HiddenTarget]()
    private var cursor: Data?
    private var suggestionInput: (backup: Backup, snapshot: String, recovery: String?)?
    private var individualReview = false

    private static func readable(_ file: Media) -> Bool {
        guard let record = file.record else { return false }
        if record.digestIssue == .absent { return record.digest == nil }
        return record.digestIssue == nil && record.digest?.count == 20
    }

    init(ledger: Ledger, store: HiddenStore, stage: @escaping StageMedia, version: @escaping SourceVersion) {
        self.ledger = ledger
        self.store = store
        self.stage = stage
        self.version = version
    }

    func review(_ backup: Backup, suggestions: Bool = false, recovery: String? = nil,
                progress: ProgressUpdate) async throws -> HiddenReview {
        stageReached = .catalogue
        candidateCount = 0
        cursor = nil
        suggestionInput = nil
        individualReview = suggestions
        targets.removeAll()
        guard recovery == nil || suggestions else { throw HiddenError.changed }
        await progress(recovery == nil ? "Reading backup hidden flags" : "Rechecking recovery snapshot", 0, 0)
        try Task.checkCancellation()
        let flags: Favourites
        if suggestions {
            let checked = try backup.hiddenSuggestions(diagnoseShort: true, recovery: recovery)
            suggestionInput = (backup, checked.snapshot, recovery)
            flags = checked.flags
        } else { flags = try backup.hiddenFlags(diagnoseShort: true) }
        var result = HiddenReview(rows: flags.hiddenRows, unknown: flags.unknownRows,
                                  unmatched: flags.hiddenRows - flags.flags.count)
        result.recovery = recovery != nil
        if result.unmatched > 0 { result.gaps[.mapping] = result.unmatched }
        if suggestions { result.suggestions = [] }
        guard !flags.flags.isEmpty else { return result }
        stageReached = .matching
        var groups = [([Media], Bool, String)]()
        for item in backup.inventory.groups.values {
            try Task.checkCancellation()
            let marked = item.originals.filter { flags.flags[$0.id] == true }
            guard !marked.isEmpty else { continue }
            let parts = item.originals.sorted { !$0.video && $1.video }
            guard marked.count == 1, parts.first?.id == marked.first?.id,
                  parts.count == 1 || (parts.count == 2 && !parts[0].video && parts[1].video &&
                                      !flags.separateMovies.contains(parts[0].id)) else {
                result.unmatched += marked.count
                result.gaps[.mapping, default: 0] += marked.count
                continue
            }
            let sourceLabel = parts.map(\.name).joined(separator: " + ")
            groups.append((parts, false, sourceLabel))
            if !item.edits.isEmpty {
                let stem = (parts[0].name as NSString).deletingPathExtension
                let parent = (item.id as NSString).deletingLastPathComponent
                let edits = item.edits.sorted { !$0.video && $1.video }
                guard edits.allSatisfy({ backup.inventory.mutationSources[$0.id] == "\(parent)/\(stem)" }),
                      edits.count == 1 || (edits.count == 2 && !edits[0].video && edits[1].video)
                else { result.unmatched += 1; result.gaps[.mapping, default: 0] += 1; continue }
                groups.append((edits, true, sourceLabel))
            }
        }
        candidateCount = groups.count
        func unavailable(_ label: String, render: Bool, _ gap: HiddenGap) {
            result.unavailable += 1
            if result.global == nil { result.gaps[gap, default: 0] += 1 }
            if suggestions { result.unavailableRows.append((render ? "Render of " : "Original • ") + label) }
        }
        stageReached = .records
        await progress("Checking local import history", 0, 0)
        try Task.checkCancellation()
        let cache: ScanCache
        let scope: Data
        let baseline: QuickBaseline
        let records: QuickRecords
        var blocker = HiddenGap.cache
        do {
            guard let savedCache = try ledger.checkedSnapshot() else { throw HiddenError.scope }
            cache = savedCache
            blocker = .baseline
            guard let saved = cache.quick else { throw HiddenError.scope }
            blocker = .cursor
            guard let token = cache.cursor, !token.isEmpty else { throw HiddenError.scope }
            scope = token
            baseline = saved
            blocker = .history
            records = try ledger.records(saved, targetedOnly: true)
            stageReached = .authorization
            await progress("Waiting for Photos access. Allow Full Access if prompted.", 0, 0)
            try Task.checkCancellation()
            try await store.authorize()
            try Task.checkCancellation()
            await progress("Matching hidden items to local records", 0, 0)
            stageReached = .scope
            blocker = .scope
            try store.hiddenScope(scope)
        } catch {
            guard suggestions, (error as? HiddenError) == .scope || (error as? SyncError) == .needsDeep
            else { throw error }
            result.global = blocker
            for (_, render, label) in groups { unavailable(label, render: render, blocker) }
            return result
        }
        stageReached = .matching
        var shared = Set<String>()
        var seen = Set<String>()
        for source in cache.sources.values {
            try Task.checkCancellation()
            for hash in source.hashes where !seen.insert(hash).inserted { shared.insert(hash) }
        }
        seen.removeAll()
        for value in cache.resources.values {
            try Task.checkCancellation()
            for hash in value.hashes + value.alternates where !seen.insert(hash).inserted { shared.insert(hash) }
        }
        var candidates = [HiddenTarget]()
        var duplicates = Set<String>()
        var groupHashes = Set<String>()
        var overlapping = Set<String>()
        seen.removeAll()
        for (i, group) in groups.enumerated() {
            try Task.checkCancellation()
            await progress("Checking import records", i + 1, groups.count)
            let (files, render, sourceLabel) = group
            let hashes: [String]
            guard files.allSatisfy(Self.readable) else {
                unavailable(sourceLabel, render: render, .digest)
                continue
            }
            let absent = files.contains { $0.record?.digestIssue == .absent }
            let key = absent ? nil : version(files, render)
            if let key, let source = cache.sources[key] {
                result.hits += 1
                hashes = source.hashes
            } else {
                result.misses += 1
                do {
                    hashes = try await ledger.withFiles(files, stage: stage) {
                        try Candidate($0, edited: render, group: "").hashes
                    }
                    if absent {
                        result.absentMedia += 1
                        individualReview = true
                    }
                } catch is CancellationError { throw CancellationError() }
                catch SyncError.storage { throw SyncError.storage }
                catch {
                    let gap: HiddenGap
                    switch error {
                    case Problem.file: gap = .file
                    case Problem.integrity: gap = .integrity
                    case SyncError.pair: gap = .mapping
                    default: gap = .source
                    }
                    unavailable(sourceLabel, render: render, gap)
                    continue
                }
            }
            for hash in hashes where !groupHashes.insert(hash).inserted { overlapping.insert(hash) }
            let identity = hashes.joined(separator: ":")
            let kind = files.count == 2 ? "Live Photo" : files[0].video ? "Video" : "Photo"
            let expected = OriginalEvidence(kind: kind, hashes: hashes, alternates: [])
            let receipt = try ledger.lookup(identity)
            let gap: HiddenGap?
            if !expected.valid { gap = .source }
            else if receipt == "" { gap = .pending }
            else if !records.blocked.isDisjoint(with: hashes) {
                gap = receipt != nil && !records.known.contains(identity) ? .unscoped : .pending
            } else if !shared.isDisjoint(with: hashes) || records.held.contains(identity) ||
                        (baseline.exact[identity] == nil && !baseline.components.isDisjoint(with: hashes)) {
                gap = .ambiguous
            } else if receipt == nil { gap = .noReceipt }
            else if !records.known.contains(identity) { gap = .unscoped }
            else { gap = nil }
            guard gap == nil, let id = try ledger.hiddenTarget(identity, baseline: baseline) else {
                let issue = gap ?? .unscoped
                if suggestions { unavailable(sourceLabel, render: render, issue) }
                else { result.unmatched += 1; result.gaps[issue, default: 0] += 1 }
                continue
            }
            if !seen.insert(id).inserted { duplicates.insert(id) }
            candidates.append(HiddenTarget(id: id, evidence: expected, render: render, files: files, sourceLabel: sourceLabel))
        }
        stageReached = .originals
        if individualReview { result.suggestions = [] }
        for (i, target) in candidates.enumerated() {
            try Task.checkCancellation()
            guard !duplicates.contains(target.id), overlapping.isDisjoint(with: target.evidence.hashes) else {
                result.unmatched += 1
                result.gaps[.ambiguous, default: 0] += 1
                continue
            }
            await progress("Verifying existing matches", i + 1, candidates.count)
            let state: HiddenState
            result.lookups += 1
            do { state = try await store.hiddenState(target) }
            catch SyncError.resourceTimeout { state = .unavailable(.timeout) }
            catch SyncError.inaccessible { state = .unavailable(.resource) }
            catch SyncError.originalChanged { state = .unavailable(.changed) }
            switch state {
            case .visible:
                targets.append(target)
                result.ready += 1
                if individualReview {
                    let role = target.render ? "Render of" : "Original"
                    let label = "\(result.ready). \(target.evidence.kind) • \(role) \(target.sourceLabel)"
                    result.suggestions?.append(HiddenSuggestion(id: target.rowID, label: label))
                }
                if target.render { result.renders += 1 }
            case .hidden: result.already += 1
            case .unavailable(let gap): unavailable(target.sourceLabel, render: target.render, gap)
            }
        }
        try Task.checkCancellation()
        cursor = scope
        return result
    }

    func confirm(selection: Set<UUID>? = nil, progress: ProgressUpdate) async -> String {
        stageReached = .selection
        failureDiagnostic = stageReached.diagnostic(HiddenError.changed)
        guard let scope = cursor, !targets.isEmpty else { return HiddenError.changed.rawValue }
        cursor = nil
        if individualReview {
            guard let selection, !selection.isEmpty, selection.isSubset(of: Set(targets.map(\.rowID)))
            else { return HiddenError.changed.rawValue }
            targets.removeAll { !selection.contains($0.rowID) }
        } else if selection != nil { return HiddenError.changed.rawValue }
        failureDiagnostic = nil
        var confirmed = 0, skipped = 0
        var stop = ""
        do {
            for start in stride(from: 0, to: targets.count, by: 32) {
                stageReached = .scope
                try Task.checkCancellation()
                try store.hiddenScope(scope)
                var batch = [HiddenTarget]()
                for i in start..<min(start + 32, targets.count) {
                    try Task.checkCancellation()
                    await progress("Rechecking before hiding", i + 1, targets.count)
                    if individualReview {
                        stageReached = .source
                        let target = targets[i]
                        guard target.files.allSatisfy(Self.readable) else { throw HiddenError.changed }
                        try await ledger.withFiles(target.files, stage: stage) { parts in
                            let checked = try Candidate(parts, edited: target.render, group: "")
                            guard checked.hashes == target.evidence.hashes,
                                  try ledger.lookup(checked.identity) == target.id else { throw HiddenError.changed }
                        }
                    }
                    stageReached = .originals
                    if try await store.hiddenState(targets[i]) == .visible { batch.append(targets[i]) }
                    else if individualReview { throw HiddenError.changed }
                    else { skipped += 1 }
                }
                guard !batch.isEmpty else { continue }
                if let input = suggestionInput {
                    stageReached = .revalidation
                    await progress("Checking catalogue consistency again", 0, 0)
                    guard try input.backup.hiddenSuggestions(recovery: input.recovery).snapshot == input.snapshot
                    else { throw HiddenError.changed }
                    if input.recovery != nil {
                        try store.hiddenScope(scope)
                        for target in batch {
                            try Task.checkCancellation()
                            guard try await store.hiddenState(target) == .visible else { throw HiddenError.changed }
                        }
                    }
                }
                try Task.checkCancellation()
                stageReached = .submission
                let count = try await store.hide(batch)
                confirmed += count
                if count != batch.count { throw HiddenError.write }
            }
        } catch {
            stop = HiddenError.message(error)
            failureDiagnostic = stageReached.diagnostic(error)
        }
        return "\(confirmed) verified hidden • \(skipped) skipped • \(targets.count - confirmed - skipped) unconfirmed or not attempted. \(stop)"
    }
}

struct HideConfirmation: Identifiable {
    let id: UUID
    let selection: Set<UUID>?
    let count: Int
    let all: Bool
    let warning: String
}

@MainActor
final class HiddenModel: ObservableObject {
    @Published var confirmation: HideConfirmation?
    @Published var selected = Set<UUID>()
    var count: Int { review?.suggestions == nil ? review?.ready ?? 0 : selected.count }
    @Published private(set) var diagnostic: String?
    @Published private(set) var copyStatus = ""
    func copyDiagnostic(to board: NSPasteboard) {
        guard let diagnostic else { return }
        board.clearContents()
        copyStatus = board.setString(diagnostic, forType: .string) ? "Copied" : "Copy failed"
    }
    @Published private(set) var message = "Check previous imports. This check does not change Photos."
    @Published private(set) var review: HiddenReview?
    @Published private(set) var task: Task<Void, Never>?
    @Published private(set) var cancelling = false
    private var session: HiddenSession?
    private let backup: Backup
    private let makeSession: () throws -> HiddenSession

    init(backup: Backup, makeSession: @escaping () throws -> HiddenSession) {
        self.backup = backup
        self.makeSession = makeSession
    }

    private func progress(_ stage: String, _ done: Int, _ total: Int) {
        guard !cancelling else { return }
        message = total == 0 ? "\(stage)…" : "\(stage) — \(done) of \(total)"
    }

    func cancel() {
        cancelling = true
        message = "Cancelling… Waiting for any pending permission prompt or operation."
        task?.cancel()
    }

    @Published private(set) var recoverySnapshot: String?

    func check(recover: Bool = false) {
        guard task == nil, confirmation == nil else { return }
        let recovery = recover ? recoverySnapshot : nil
        guard !recover || recovery != nil else { return }
        recoverySnapshot = nil
        selected.removeAll()
        message = "Opening backup catalogue record…"
        diagnostic = nil
        copyStatus = ""
        session = nil
        review = nil
        task = Task {
            defer { task = nil; cancelling = false }
            var stage = HiddenStage.manifest
            var worker: HiddenSession?
            do {
                try Task.checkCancellation()
                // Only the manifest itself can enable suggestion review, never a downstream error.
                let suggestions: Bool
                do {
                    _ = try backup.inventory.hiddenCatalogue()
                    suggestions = false
                } catch CatalogueDigestError.absent {
                    _ = try backup.inventory.hiddenCatalogue(suggestions: true)
                    suggestions = true
                }
                stage = .openingHistory
                message = "Opening local import history…"
                let next = try await Task.detached(operation: makeSession).value
                worker = next
                try Task.checkCancellation()
                let summary = try await next.review(backup, suggestions: suggestions, recovery: recovery, progress: progress)
                try Task.checkCancellation()
                review = summary
                diagnostic = summary.diagnostic
                if summary.ready > 0 { session = next }
                message = summary.outcome
            } catch {
                if !Task.isCancelled {
                    diagnostic = (worker?.stageReached ?? stage).diagnostic(error)
                    if let worker, worker.candidateCount > 0 {
                        diagnostic?.append("\nGlobal stop: \(worker.candidateCount) candidates; no selections available.")
                        if (error as? SyncError) == .denied { diagnostic?.append("\n" + HiddenGap.permission.rawValue) }
                    }
                    if (error as? CatalogueError) == .wal || (error as? CatalogueLengthError)?.reason == .shorter {
                        diagnostic?.append("\n" + backup.inventory.walDiagnostic)
                    }
                    if !recover, worker?.stageReached == .catalogue {
                        recoverySnapshot = (error as? CatalogueLengthError)?.recoverySnapshot
                    }
                }
                message = Task.isCancelled ? "Check cancelled. Nothing was changed." :
                    "Check failed. " + HiddenError.message(error)
                if recoverySnapshot != nil {
                    message = "CAT11S • Size mismatch. Recovery flags are unverified and may be stale."
                }
            }
        }
    }

    func requestHide(all: Bool) {
        guard task == nil, confirmation == nil, session != nil, let review, review.ready > 0 else { return }
        let eligible = review.suggestions.map { Set($0.map(\.id)) }
        let selection = all ? eligible : selected
        guard all || (!selected.isEmpty && eligible.map({ selected.isSubset(of: $0) }) == true) else { return }
        let total = selection?.count ?? review.ready
        guard total > 0, !all || total == review.ready else { return }
        let scope = all ? "All eligible matches in this review will be hidden, including any unchecked matches." :
            "Only the selected matches will be hidden."
        let caution = review.suggestions == nil ? "" :
            (review.recovery ? "Recovery flags are unverified and may be stale. " : "The hidden flags are unverified. ")
        confirmation = HideConfirmation(id: review.id, selection: selection, count: total, all: all,
            warning: "\(caution)\(scope) This removes them from normal library views and may sync through iCloud. Only hidden status changes. To undo, unhide in Photos.")
    }

    func confirm(_ request: HideConfirmation) {
        guard task == nil, let worker = session, review?.id == request.id else { return }
        confirmation = nil
        session = nil
        review = nil
        message = "Rechecking matches…"
        task = Task {
            defer { task = nil; cancelling = false }
            message = await worker.confirm(selection: request.selection, progress: progress)
            diagnostic = worker.failureDiagnostic
        }
    }
}

private struct HiddenCheckButton: NSViewRepresentable {
    let model: HiddenModel
    var recover = false
    var hideAll = false

    final class Coordinator: NSObject {
        let model: HiddenModel
        init(_ model: HiddenModel) { self.model = model }
        @MainActor @objc func press() { model.check() }
        @MainActor @objc func review() { model.check(recover: true) }
        @MainActor @objc func bulk() { model.requestHide(all: true) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: hideAll ? "Hide All Matches…" : recover ? "Review Recovery Suggestions" : "Check Hidden Items",
                              target: context.coordinator,
                              action: hideAll ? #selector(Coordinator.bulk) : recover ? #selector(Coordinator.review) : #selector(Coordinator.press))
        button.bezelStyle = .rounded
        button.setAccessibilityIdentifier(hideAll ? "hiddenAll" : recover ? "hiddenRecovery" : "hiddenCheck")
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {}
}

struct HiddenSheet: View {
    @StateObject private var model: HiddenModel
    @Environment(\.dismiss) private var dismiss

    init(backup: Backup, makeSession: @escaping () throws -> HiddenSession) {
        _model = StateObject(wrappedValue: HiddenModel(backup: backup, makeSession: makeSession))
    }

    init(model: HiddenModel) {
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Sync Hidden Items", systemImage: "eye.slash").font(.title2.bold())
            HStack(alignment: .top) {
                if model.task != nil { ProgressView().controlSize(.small) }
                Text(model.message).font(.headline).monospacedDigit()
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("hiddenStatus")
            }.frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if model.recoverySnapshot != nil || model.review?.recovery == true {
                        Label("Read-only recovery from the main file only. No catalogue digest or WAL is listed. Review local filenames carefully. Select only items you recognize.", systemImage: "exclamationmark.triangle")
                    } else if model.review?.suggestions != nil && model.review?.absentMedia == 0 {
                        Label("Read-only review. The catalogue has no digest. SQLite consistency cannot authenticate these flags. Select only items you recognize.", systemImage: "exclamationmark.triangle")
                    }
                    if let review = model.review, review.absentMedia > 0 {
                        Label("Some media have no stored digest. Matching all original bytes does not authenticate hidden flags. Review each selection.", systemImage: "exclamationmark.triangle")
                    }
                    if let diagnostic = model.diagnostic {
                        HStack {
                            Button("Copy Diagnostic") { model.copyDiagnostic(to: .general) }
                            Text(model.copyStatus).font(.callout)
                        }
                        Text(verbatim: diagnostic).font(.callout).monospacedDigit().textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let review = model.review, model.diagnostic == nil { Text(review.text).monospacedDigit() }
                    if let rows = model.review?.suggestions {
                        LazyVStack(alignment: .leading) {
                            ForEach(rows) { row in
                                Toggle(isOn: Binding(get: { model.selected.contains(row.id) }, set: { checked in
                                    if checked { model.selected.insert(row.id) }
                                    else { model.selected.remove(row.id) }
                                })) { Text(verbatim: row.label) }.toggleStyle(.checkbox)
                            }
                            if let unavailable = model.review?.unavailableRows, !unavailable.isEmpty {
                                DisclosureGroup("No verified Mac match (\(unavailable.count))") {
                                    LazyVStack(alignment: .leading) {
                                        ForEach(unavailable.indices, id: \.self) { Text(verbatim: unavailable[$0]) }
                                    }
                                }
                            }
                        }
                    }
                    Text("Requires Full Access to the System Photo Library. No imports, library scan or downloads.")
                    Text("Locked Hidden albums, missing records or unavailable originals can prevent verification. Nothing is unhidden.")
                    Label("iCloud Photos may sync hiding to other devices.", systemImage: "exclamationmark.triangle")
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.id(model.diagnostic ?? "details")
            HStack {
                if model.task != nil {
                    Text("Submitted changes may finish.").font(.callout)
                    Spacer()
                    Button("Cancel", action: model.cancel).disabled(model.cancelling)
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if let review = model.review, review.ready > 0 {
                        HiddenCheckButton(model: model, hideAll: true).fixedSize()
                        if review.suggestions != nil {
                            Button("Hide \(model.count) Items…") { model.requestHide(all: false) }
                                .disabled(model.count == 0)
                                .buttonStyle(.borderedProminent)
                        }
                    } else if model.recoverySnapshot != nil {
                        HiddenCheckButton(model: model, recover: true).fixedSize()
                    } else {
                        HiddenCheckButton(model: model).fixedSize()
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
        }.padding(18).frame(minWidth: 400, idealWidth: 510, minHeight: 300, idealHeight: 360)
            .alert(item: $model.confirmation) { request in
                Alert(title: Text("Hide \(request.count) items in Photos?"), message: Text(request.warning),
                      primaryButton: .destructive(Text(request.all ? "Hide All Matches" : "Hide Selected Items")) {
                          model.confirm(request)
                      }, secondaryButton: .cancel())
            }
            .interactiveDismissDisabled(model.task != nil)
    }
}
