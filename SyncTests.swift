import Foundation
import CryptoKit
import SQLite3
import SwiftUI

private actor ReadMeter {
    var calls = 0
    var active = 0
    var peak = 0
    var bytes = 0
    func read(_ data: Data?, pause: Bool) async throws -> AssetRead {
        calls += 1
        active += 1
        defer { active -= 1 }
        peak = max(peak, active)
        if pause || calls <= 4 { try await Task.sleep(for: .milliseconds(2)) }
        try Task.checkCancellation()
        bytes += data?.count ?? 0
        let hashes = data.map { [fingerprint($0)] } ?? []
        return AssetRead(evidence: OriginalEvidence(kind: "Photo", hashes: hashes, alternates: []),
                         complete: data != nil)
    }
}

private final class MockPhotos: PhotoStore {
    var quickCursor: Data?
    var validations = 0
    var reconciliations = 0
    func beginQuick(cursor: Data) throws -> Bool {
        quickCursor = cursor
        try checkQuickScope()
        return library.albumExists
    }
    func checkQuickScope() throws {
        guard authorized else { throw SyncError.denied }
        guard quickCursor == scope, !expired else { throw SyncError.needsDeep }
        guard !stale else { throw SyncError.album }
    }
    var marked = [String]()
    var changedEvidence: OriginalEvidence?
    func verifyFavourite(_ match: FavouriteMatch) async throws -> Bool {
        !unreadable.contains(match.asset) && (changedEvidence ?? library.baseline[match.asset]) == match.expected
    }
    func markFavourites(_ matches: [FavouriteMatch]) async throws {
        try await validate()
        marked += matches.map(\.asset)
    }
    var authorized = true
    var library = LibraryIndex()
    var rejected = Set<String>()
    var interruptAfterCommit = false
    var holdWrite: ((URL) async -> Void)?
    var stale = false
    var validateUpdates: (() async throws -> Void)?
    var inserts = [Candidate]()
    var scans = 0
    var expected: Data?
    var originals = [String: Data]()
    var changed = Set<String>()
    var scope = Data([1])
    var bytes = 0
    var unreadable = Set<String>()
    var meter = ReadMeter()
    var expired = false
    var pause = false
    var versions = [String: String]()
    var lastIndex = LibraryIndex()

    func authorize() async throws {
        if !authorized { throw SyncError.denied }
    }
    func index(previous: ScanCache, progress: ProgressUpdate) async throws -> LibraryIndex {
        scans += 1
        if originals.isEmpty { return library }
        let ids = originals.keys.sorted()
        let counter = ReadMeter()
        meter = counter
        let result = try await PhotoScan.run(count: ids.count, previous: previous, cursor: scope, changes: { old in
            guard old == self.scope, !self.expired else { throw SyncError.history }
            return self.changed
        }, asset: { i in
            let id = ids[i]
            let data = self.unreadable.contains(id) ? nil : self.originals[id]
            let wait = self.pause
            return ScanAsset(id: id, kind: "Photo", version: self.versions[id] ?? "1") {
                try await counter.read(data, pause: wait)
            }
        }, progress: progress)
        bytes = await counter.bytes
        lastIndex = result
        return result
    }
    func validate() async throws {
        validations += 1
        if stale { throw SyncError.changed }
        if !authorized { throw SyncError.denied }
        try await validateUpdates?()
    }
    func validateCandidate(_ parts: [Staged]) async throws { try await validate() }
    func reconcile() throws -> String? {
        reconciliations += 1
        return try finalCheck?()
    }
    var finalCheck: (() throws -> String?)?
    func insert(_ candidate: Candidate, resources: [Staged]) async throws -> String {
        if rejected.contains(candidate.identity) { throw SyncError.rejected }
        await holdWrite?(resources[0].url)
        if let expected {
            let actual = try Data(contentsOf: resources[0].url)
            precondition(actual == expected)
        }
        precondition(resources.count == candidate.files.count && library.exact[candidate.identity] == nil)
        let id = UUID().uuidString
        inserts.append(candidate)
        library.exact[candidate.identity] = id
        library.components.formUnion(candidate.hashes)
        library.assets.insert(id)
        if interruptAfterCommit { throw SyncError.unverified }
        return id
    }
}

func syncTests(backup: Backup, summary: Summary, parent: URL, png: Data) async throws {
    try await hiddenTests(backup, summary, parent)
    try await diagnosticTests(backup, summary, parent)
    try await modeTests(backup, summary, parent, png)
    try await recoveryTests(backup, summary, parent, png)
    try await readWaitTests()
    try await validationBurstTests()
    try await candidateCheckTests()
    try await batchTests()
    try await CacheTests.run(backup: backup, item: summary.items[0], parent: parent, png: png)
    try await runSyncTests(backup: backup, summary: summary, parent: parent, png: png)
}

private final class HiddenMock: HiddenStore {
    var pause = false
    var originals = [String: OriginalEvidence]()
    var hidden = Set<String>()
    var fetches = [String]()
    var reads = 0
    var writes = 0
    var fail = false
    var denied = false
    func authorize() async throws {
        if pause { try await Task.sleep(for: .seconds(10)) }
        if denied { throw SyncError.denied }
    }
    func hiddenScope(_ cursor: Data) throws {
        guard cursor == Data([1]) else { throw HiddenError.scope }
    }
    func hiddenState(_ target: HiddenTarget) async throws -> HiddenState {
        fetches.append(target.id)
        guard let original = originals[target.id] else { return .unavailable(.missing) }
        if hidden.contains(target.id) { return .hidden }
        reads += original.hashes.count
        return original == target.evidence ? .visible : .unavailable(.changed)
    }
    func hide(_ targets: [HiddenTarget]) async throws -> Int {
        precondition((1...32).contains(targets.count))
        writes += 1
        if fail { throw HiddenError.write }
        hidden.formUnion(targets.map(\.id))
        return targets.count
    }
}

@MainActor
private func hiddenSheetTests(_ backup: Backup, _ worker: HiddenSession, _ photos: HiddenMock) async throws {
    let model = HiddenModel(backup: backup) { worker }
    photos.pause = true
    model.check()
    precondition(model.task != nil && model.message.contains("Opening"))
    model.cancel()
    await model.task?.value
    precondition(model.message.contains("cancelled") && model.task == nil)
    photos.pause = false
    let unexpected = NSError(domain: "PRIVATE_SENTINEL", code: 123456, userInfo: [NSLocalizedDescriptionKey: "PRIVATE_SENTINEL"])
    for error: Error in [CatalogueError.missing, CatalogueError.wal, CatalogueDigestError.absent, SyncError.busy, SyncError.storage, unexpected] {
        let failure = HiddenModel(backup: backup) { throw error }
        failure.check()
        await failure.task?.value
        precondition(failure.message.contains(HiddenError.message(error)) && failure.task == nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        failure.copyDiagnostic(to: board)
        let copied = board.string(forType: .string) ?? ""
        precondition(copied.contains("Stage: openingHistory") && failure.review == nil && failure.copyStatus == "Copied")
        precondition(!copied.contains("PRIVATE_SENTINEL") && !copied.contains("123456"))
    }
    precondition(HiddenReview().outcome.contains("No confirmed"))
    let host = NSHostingView(rootView: HiddenSheet(model: model))
    let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.frame = frame
    host.layoutSubtreeIfNeeded()
    func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    func press() throws {
        host.layoutSubtreeIfNeeded()
        guard let button = views(host).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Check Hidden Items" })
        else { throw HiddenError.changed }
        let bounds = button.convert(button.bounds, to: host)
        precondition(host.bounds.contains(bounds) && bounds.width > 100 && bounds.height > 15)
        button.performClick(nil)
        precondition(model.task != nil && model.message.contains("Opening"))
    }
    try press()
    await model.task?.value
    precondition(model.message.contains("Full Photos access") && model.task == nil)
    precondition(model.diagnostic?.contains("authorization\nReason: denied") == true)
    precondition(model.diagnostic?.contains("Global stop: 4 candidates") == true)
    photos.denied = false
    photos.pause = true
    try press()
    for _ in 0..<100 where !model.message.contains("Waiting for Photos") {
        try await Task.sleep(for: .milliseconds(10))
    }
    precondition(model.message.contains("Waiting for Photos"))
    model.cancel()
    await model.task?.value
    precondition(model.message.contains("cancelled"))
    photos.pause = false
    try press()
    await model.task?.value
    host.layoutSubtreeIfNeeded()
    precondition(model.review?.ready == 4 && model.message.contains("Check complete") && photos.writes == 0)
    guard let scroll = views(host).first(where: { $0 is NSScrollView }) else { throw HiddenError.changed }
    let content = scroll.convert(scroll.bounds, to: host)
    precondition(content.minY > 65 && content.height > 60 && content.maxY < 260)
    print("PASS: 400x300 offscreen Check button → denial, pending access, cancellation, 4 visible matches, no writes; scroll area \(content)")
    photos.fetches.removeAll()
    photos.reads = 0
    photos.denied = true
}

@MainActor
func suggestionTests(_ backup: Backup, _ parent: URL, _ catalogue: URL, recovery: Bool = false) async throws {
    let base = parent.appendingPathComponent(recovery ? "hidden-recovery-ledger" : "suggestions")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    let ledger = try Ledger(parent: base, outside: backup.root)
    let photos = HiddenMock()
    let baseline = QuickBaseline(index: LibraryIndex(), held: [])
    var cache = ScanCache(quick: baseline, cursor: Data([1]))
    let items = backup.inventory.items
    for file in [items[0].originals[0], items[3].originals[0]] {
        let hash = fingerprint(try backup.bytes(file))
        let id = file.name
        photos.originals[id] = OriginalEvidence(kind: "Photo", hashes: [hash], alternates: [])
        try ledger.save(hash, asset: id, generation: baseline.generation)
        let key = backup.sourceVersion([file], edited: false)!
        cache.sources[key] = SourceIdentity(hashes: [hash], usesManifestDate: false)
    }
    try ledger.publish(cache)
    let worker = HiddenSession(ledger: ledger, store: photos, stage: { file, url in
        if file.name == "IMG_0004.JPG" {
            // The second synthetic still has no embedded metadata.
            let hash = try backup.stream(file, to: url)
            return Staged(file: file, url: url, signature: Signature(hash: hash, pairingID: nil, capture: nil))
        }
        return try await backup.stage(file, at: url)
    }, version: backup.sourceVersion)
    let model = HiddenModel(backup: backup) { worker }
    let host = NSHostingView(rootView: HiddenSheet(model: model))
    let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.frame = frame
    func buttons(_ view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap(buttons)
    }
    func click(_ title: String) throws {
        host.layoutSubtreeIfNeeded()
        guard let button = buttons(host).first(where: { $0.title == title }) else { throw HiddenError.changed }
        precondition(host.bounds.contains(button.convert(button.bounds, to: host)))
        button.performClick(nil)
        if title == "Hide All Matches…" { precondition(model.task == nil && model.confirmation != nil) }
        else { precondition(model.task != nil) }
    }
    try click("Check Hidden Items")
    await model.task?.value
    let token = model.recoverySnapshot
    if recovery {
        guard let token else { fatalError(model.diagnostic ?? "No diagnostic") }
        precondition(model.review == nil && photos.fetches.isEmpty && !model.diagnostic!.contains(token))
        try click("Review Recovery Suggestions")
        await model.task?.value
        precondition(model.review?.recovery == true && model.message.contains("stale"))
    } else { precondition(model.message.contains("CAT07A") && token == nil) }
    precondition(model.review?.unavailable == 2)
    let details = NSPasteboard.withUniqueName()
    defer { details.releaseGlobally() }
    model.copyDiagnostic(to: details)
    let summary = details.string(forType: .string) ?? ""
    precondition(summary.contains("Per-item checks:") && summary.contains("Photos lookups: 2"))
    precondition(!summary.contains("IMG_") && !summary.contains(backup.root.path))
    guard let rows = model.review?.suggestions, let row = rows.first(where: { $0.label.contains("IMG_0001.PNG") })
    else { fatalError() }
    precondition(rows.count == 2 && model.count == 0 && photos.writes == 0)
    model.requestHide(all: false)
    precondition(model.confirmation == nil && model.task == nil && photos.writes == 0)
    model.selected.insert(row.id)
    precondition(model.count == 1 && photos.writes == 0)
    try click("Hide All Matches…")
    guard let bulk = model.confirmation else { fatalError() }
    precondition(bulk.count == 2 && bulk.selection == Set(rows.map(\.id)) && bulk.warning.contains("iCloud"))
    precondition(!recovery || bulk.warning.contains("stale"))
    model.confirmation = nil
    precondition(model.selected == [row.id] && photos.writes == 0)
    model.requestHide(all: recovery)
    guard let approved = model.confirmation else { fatalError() }
    precondition(approved.count == (recovery ? 2 : 1) && photos.writes == 0)
    model.confirm(approved)
    await model.task?.value
    precondition(photos.hidden == (recovery ? ["IMG_0001.PNG", "IMG_0004.JPG"] : ["IMG_0001.PNG"]) && photos.writes == 1)
    photos.hidden.removeAll()
    let noop: ProgressUpdate = { _,_,_ in }
    _ = try await worker.review(backup, suggestions: true, recovery: token, progress: noop)
    _ = await worker.confirm(selection: [row.id], progress: noop)
    precondition(photos.writes == 1)
    let refreshed = try await worker.review(backup, suggestions: true, recovery: token, progress: noop)
    guard let next = refreshed.suggestions?.first(where: { $0.label.contains("IMG_0001.PNG") }) else { fatalError() }
    let original = try readLocal(catalogue)
    var changed = original
    changed[0] ^= 1
    try changed.write(to: catalogue)
    _ = await worker.confirm(selection: recovery ? Set(refreshed.suggestions!.map(\.id)) : [next.id], progress: noop)
    try original.write(to: catalogue)
    precondition(photos.writes == 1)
    if recovery {
        model.check()
        await model.task?.value
        precondition(model.recoverySnapshot != nil)
        model.check(recover: true)
        model.cancel()
        await model.task?.value
        precondition(model.review == nil && model.recoverySnapshot == nil && photos.writes == 1)
        print("PASS: CAT11S compact Hide All Matches, partial selection preserved on cancel, two confirmed, stale bulk blocked")
        return
    }
    try ledger.publish(ScanCache())
    try click("Check Hidden Items")
    await model.task?.value
    precondition(model.review?.unavailableRows.count == 4 && model.count == 0 && photos.writes == 1)
    model.requestHide(all: true)
    precondition(model.confirmation == nil && model.task == nil)
    precondition(model.diagnostic?.contains("Stage: records") == true)
    precondition(model.diagnostic?.contains("Global blocker (4 candidates)") == true && model.review?.global == .baseline)
    cache.cursor = Data([2])
    try ledger.publish(cache)
    let wrongLibrary = try await worker.review(backup, suggestions: true, progress: noop)
    precondition(wrongLibrary.global == .scope && wrongLibrary.lookups == 0 && wrongLibrary.ready == 0)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let expected = original.count - 16
    for (delta, code, direction) in [(-16, "CAT11S", "shorter"), (32, "CAT11L", "longer")] {
        let actual = expected + delta
        try Data(repeating: 0, count: actual).write(to: catalogue)
        try click("Check Hidden Items")
        await model.task?.value
        precondition(model.message.contains(code) && model.review == nil && photos.writes == 1)
        model.copyDiagnostic(to: board)
        let copied = board.string(forType: .string) ?? ""
        precondition(copied == model.diagnostic && copied.contains("Stage: catalogue\nReason: \(code)"))
        precondition(copied.contains("Actual (encrypted Photos.sqlite): \(actual) bytes\nExpected (manifest): \(expected) bytes\nDifference: \(abs(delta)) bytes \(direction)"))
        if delta < 0 {
            precondition(copied.contains("SQLite header: invalid") && copied.contains("integrity_check: not run"))
            precondition(copied.contains("Matching Photos.sqlite-wal in manifest (file records): not listed"))
        } else { precondition(!copied.contains("Decryption:")) }
        precondition(!copied.contains(catalogue.lastPathComponent) && !copied.contains(backup.root.path))
    }
    try original.write(to: catalogue)
    print("PASS: CAT11S/L sheet and private clipboard match exact encrypted and manifest bytes, direction and difference")
    print("PASS: direct CAT07A Check, 2 exact + 2 unavailable, only 1 selected, stale input blocked, 4 read-only without cache")
}

func absentMediaTests(_ backup: Backup, _ parent: URL, invalid: Int? = nil) async throws {
    let base = parent.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    let ledger = try Ledger(parent: base, outside: backup.root)
    let photos = HiddenMock()
    let baseline = QuickBaseline(index: LibraryIndex(), held: [])
    try ledger.publish(ScanCache(quick: baseline, cursor: Data([1])))
    let noop: ProgressUpdate = { _,_,_ in }
    let items = backup.inventory.items
    let still = items[0].originals[0]
    let pair = UUID()
    var mismatchedPair = false
    let worker = HiddenSession(ledger: ledger, store: photos, stage: { file, url in
        if file.id == still.id { return try await backup.stage(file, at: url) }
        // Synthetic movie/render bytes have no embedded metadata. Use real streaming and mock only metadata.
        let hash = try backup.stream(file, to: url)
        return Staged(file: file, url: url, signature: Signature(hash: hash,
            pairingID: file.video && mismatchedPair ? nil : pair, capture: nil))
    }, version: backup.sourceVersion)
    let token: String
    do { _ = try await worker.review(backup, suggestions: true, progress: noop); fatalError() }
    catch let error as CatalogueLengthError { token = error.recoverySnapshot! }
    func review() async throws -> HiddenReview {
        try await worker.review(backup, suggestions: true, recovery: token, progress: noop)
    }
    let first = try await review()
    precondition(photos.fetches.isEmpty && photos.writes == 0 && first.ready == 0)
    if let invalid {
        precondition(first.gaps[invalid == 20 ? .integrity : .digest] == 4 && first.absentMedia == 0)
        return
    }
    precondition(first.gaps[.noReceipt] == 4 && first.absentMedia == 4)
    let groups = [[still], items[2].originals.sorted { !$0.video && $1.video }, items[3].originals, items[3].edits]
    for (i, group) in groups.enumerated() {
        let hashes = try group.map { fingerprint(try backup.bytes($0)) }
        let id = "private-target-\(i)"
        try ledger.save(hashes.joined(separator: ":"), asset: id, generation: baseline.generation)
        photos.originals[id] = OriginalEvidence(kind: hashes.count == 2 ? "Live Photo" : "Photo", hashes: hashes, alternates: [])
    }
    let plan = try await review()
    precondition(plan.hits == 0 && plan.misses == 4 && plan.ready == 4 && plan.renders == 1)
    precondition(photos.fetches.count == 4 && photos.reads == 5 && photos.writes == 0)
    precondition(plan.diagnostic?.contains("private-target") == false)
    let row = plan.suggestions!.first { $0.label.contains(still.name) }!
    let path = backup.root.appendingPathComponent(String(still.id.prefix(2))).appendingPathComponent(still.id)
    let original = try readLocal(path)
    try original.dropLast(16).write(to: path)
    _ = await worker.confirm(selection: [row.id], progress: noop)
    precondition(photos.writes == 0)
    let short = try await review()
    precondition(short.gaps[.integrity] == 1)
    try FileManager.default.removeItem(at: path)
    let missing = try await review()
    precondition(missing.gaps[.file] == 1)
    try original.write(to: path)
    mismatchedPair = true
    let incomplete = try await review()
    precondition(incomplete.ready == 3 && incomplete.gaps[.mapping] != nil)
    mismatchedPair = false
    let checked = try await review()
    let selected = checked.suggestions!.first { $0.label.contains(still.name) }!
    _ = await worker.confirm(selection: [selected.id], progress: noop)
    precondition(photos.hidden == ["private-target-0"] && photos.writes == 1)
    print("PASS: absent media digests, 4 misses, 4 scoped lookups, 5 components including Live and render, stale/short/missing blocked")
}

private func hiddenTests(_ backup: Backup, _ summary: Summary, _ parent: URL) async throws {
    let base = parent.appendingPathComponent("hidden-test")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    let ledger = try Ledger(parent: base, outside: backup.root)
    let noop: ProgressUpdate = { _,_,_ in }
    let photos = HiddenMock()
    var stages = 0
    let worker = HiddenSession(ledger: ledger, store: photos, stage: { _,_ in
        stages += 1
        throw Problem.file
    }, version: backup.sourceVersion)
    do { _ = try await worker.review(backup, progress: noop); fatalError() } catch HiddenError.scope {}
    let pair = summary.items[2].originals.sorted { !$0.video && $1.video }
    let groups = [summary.items[0].originals, pair, summary.items[3].originals, summary.items[3].edits]
    var cache = ScanCache(cursor: Data([1]))
    let baseline = QuickBaseline(index: LibraryIndex(unreadable: 1), held: [])
    cache.quick = baseline
    for (i, files) in groups.enumerated() {
        let hashes = files.map { fingerprint(Data($0.id.utf8)) }
        let key = backup.sourceVersion(files, edited: i == 3)!
        cache.sources[key] = SourceIdentity(hashes: hashes, usesManifestDate: false)
        let id = "target\(i)"
        try ledger.save(hashes.joined(separator: ":"), asset: id, generation: baseline.generation)
        photos.originals[id] = OriginalEvidence(kind: files.count == 2 ? "Live Photo" : "Photo", hashes: hashes, alternates: [])
    }
    for i in 0..<14000 { photos.originals["unrelated\(i)"] = photos.originals["target0"] }
    do { _ = try ledger.records(baseline); fatalError() } catch SyncError.needsDeep {}
    try ledger.publish(cache)
    photos.denied = true
    try await hiddenSheetTests(backup, worker, photos)
    do { _ = try await worker.review(backup, progress: noop); fatalError() } catch SyncError.denied {}
    photos.denied = false
    photos.hidden.insert("target0")
    let review = try await worker.review(backup, progress: noop)
    precondition(review.ready == 3 && review.already == 1 && review.renders == 1 && review.unmatched == 3)
    precondition(!review.text.contains("IMG") && photos.writes == 0 && photos.fetches.count == 4 && photos.reads == 4)
    let pairEvidence = photos.originals["target1"]!
    photos.originals["target1"] = OriginalEvidence(kind: "Live Photo", hashes: [pairEvidence.hashes[0], "changed"], alternates: [])
    let result = await worker.confirm(progress: noop)
    precondition(result.contains("2 verified") && photos.hidden == ["target0", "target2", "target3"])
    precondition(photos.fetches.count == 7 && photos.reads == 8 && stages == 0)
    precondition(photos.fetches.allSatisfy { $0.hasPrefix("target") })
    print("PASS: hidden review + confirm, 14k unrelated assets, \(photos.fetches.count) targeted mock lookups, \(photos.reads) related resource reads, 0 unrelated reads, \(stages) stages, changed Live pair skipped, render verified")
    _ = await worker.confirm(progress: noop)
    precondition(photos.writes == 1)
    photos.originals["target1"] = pairEvidence
    _ = try await worker.review(backup, progress: noop)
    photos.fail = true
    let failed = await worker.confirm(progress: noop)
    precondition(failed.contains(HiddenError.write.rawValue) && photos.writes == 2)
    photos.fail = false
    photos.hidden.insert("target1")
    let repeatReview = try await worker.review(backup, progress: noop)
    precondition(repeatReview.ready == 0 && repeatReview.already == 4)
    photos.originals["target1"] = nil
    try ledger.save(photos.originals["target0"]!.hashes[0], asset: "")
    let blocked = try await worker.review(backup, progress: noop)
    precondition(blocked.ready == 0 && blocked.unavailable == 1 && blocked.unmatched == 4)
    precondition(blocked.gaps[.pending] == 1 && blocked.gaps[.missing] == 1)
    precondition(blocked.hits == 4 && blocked.lookups == 3)
    var allUnavailable = HiddenReview(rows: 80, unavailable: 80)
    allUnavailable.global = .scope
    precondition(allUnavailable.diagnostic?.contains("Global blocker (80 candidates)") == true)
    allUnavailable.global = nil
    allUnavailable.gaps = [.noReceipt: 60, .resource: 20]
    precondition(allUnavailable.diagnostic?.contains("60 • No scoped candidate") == true)
    precondition(allUnavailable.diagnostic?.contains("20 • Original unavailable") == true)
    print("PASS: hidden scoped receipts despite unrelated unreadable baseline; Quick still blocked; missing and pending counted")
}

private func diagnosticTests(_ backup: Backup, _ summary: Summary, _ parent: URL) async throws {
    let secret = "SENTINEL_PRIVATE"
    let hash = fingerprint(Data(secret.utf8))
    let sensitive = "/Users/\(secret)/\(secret).heic"
    let unknown = NSError(domain: secret, code: 987654, userInfo: [NSLocalizedDescriptionKey: sensitive])
    func check(_ report: DiagnosticReport, _ outcome: DiagnosticReport.Outcome) throws {
        let data = try report.json()
        let text = String(decoding: data, as: UTF8.self)
        precondition(!text.contains(secret) && !text.contains(hash) && !text.contains("987654"))
        precondition(!text.contains("IMG_") && !text.contains("CameraRollDomain") && !text.contains("Users/"))
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(json["outcome"] as? String == outcome.rawValue && json["mode"] as? String == report.mode.rawValue)
        let preflight = json["preflight"] as! [String: Any]
        precondition(preflight["requested"] == nil && preflight["resourceRequests"] as? Int == 0)
    }
    let dir = parent.appendingPathComponent("diagnostic-test")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    let ledger = try Ledger(parent: dir, outside: backup.root)
    let store = MockPhotos()
    store.library.cursor = store.scope
    let worker = SyncSession(store: store, ledger: ledger, stage: backup.stage)
    let noop: ProgressUpdate = { _,_,_ in }
    let prep = Diagnostics()
    _ = try await Diagnostics.$current.withValue(prep) {
        try await worker.preflight([summary.items[0]], edits: false, unsupported: [sensitive], progress: noop)
    }
    let prior = prep.finish(mode: .deep, operation: .preflight)
    try check(prior, .completedWithIssues)
    precondition(prior.preflight.issuesByReason == ["unsupportedEntry": 1] && prior.preflight.cumulativeStagedBytes > 0)
    let action = Diagnostics()
    let result = await Diagnostics.$current.withValue(action) {
        await ImportStatus.$current.withValue(ImportStatus()) {
            await worker.confirm(firstFive: false, progress: noop)
        }
    }
    let success = action.finish(mode: .deep, operation: .importing, prior: prior, result: result)
    try check(success, .completed)
    precondition(success.action?.verified == 1 && success.action?.slowestItems.first?.ordinal == 1)
    precondition(success.action?.phaseMs["sourceVerification"] != nil && success.action?.unattempted == 0)
    let quick = Diagnostics()
    _ = try await Diagnostics.$current.withValue(quick) {
        try await worker.preflight([summary.items[0]], edits: false, mode: .quick, progress: noop)
    }
    let quickReport = quick.finish(mode: .quick, operation: .preflight)
    try check(quickReport, .completed)
    precondition(quickReport.preflight.indexedAssets == nil && quickReport.preflight.recordedOrPresent == 1)

    let burst = Diagnostics()
    let delta = AssetChanges(updated: Set((0..<65).map { "\(secret)\($0)" }))
    let evidence = OriginalEvidence(kind: "Photo", hashes: [hash], alternates: [])
    let baseline = Dictionary(uniqueKeysWithValues: delta.updated.map { ($0, evidence) })
    store.validateUpdates = {
        var changes = BatchChanges()
        Diagnostics.current?.history(delta)
        _ = try changes.classify(delta, own: [], baseline: baseline, metadataOnly: [])
    }
    do {
        _ = try await Diagnostics.$current.withValue(burst) {
            try await worker.preflight([], edits: false, progress: noop)
        }
        fatalError()
    } catch {
        let errorReport = burst.finish(mode: .deep, operation: .preflight, error: error)
        try check(errorReport, .error)
        precondition(errorReport.preflight.stopCode == .bulkChange && errorReport.preflight.stoppedDuring == .validation)
        precondition(errorReport.preflight.changes?.peakUnclassified == 65 && errorReport.unclassifiedUpdateLimit == 64)
    }
    let other = Diagnostics().finish(mode: .quick, operation: .preflight, error: unknown)
    try check(other, .error)
    precondition(other.preflight.stopCode == .other)
    store.validateUpdates = nil
    let candidate = Item(id: sensitive, originals: [Media(id: hash, name: sensitive, video: false, record: nil)])
    let mock = SyncSession(store: store, ledger: ledger, stage: { file, url in
        Staged(file: file, url: url, signature: Signature(hash: hash, pairingID: nil, capture: nil))
    })
    for cancel in [false, true] {
        _ = try await mock.preflight([candidate], edits: false, progress: noop)
        store.validateUpdates = {
            if cancel { throw CancellationError() }
            throw SyncError.resourceTimeout
        }
        let metrics = Diagnostics()
        let stopped = await Diagnostics.$current.withValue(metrics) {
            await ImportStatus.$current.withValue(ImportStatus()) {
                await mock.confirm(firstFive: false, progress: noop)
            }
        }
        let report = metrics.finish(mode: .deep, operation: .importing, prior: prior, result: stopped)
        try check(report, cancel ? .cancelled : .stopped)
        precondition(report.action?.stoppedDuring == .recheck && report.action?.unattempted == (cancel ? 1 : 0))
        store.validateUpdates = nil
    }
    for cancel in [false, true] {
        let trace = Diagnostics()
        trace.issue(DiagnosticCode(unknown))
        for i in 1...10 { trace.begin(i); trace.enter(.recheck); trace.endItem() }
        trace.stop(cancel ? CancellationError() : SyncError.resourceTimeout)
        let stopped = SyncResult(verified: 1, failed: [sensitive + hash], stopped: sensitive,
                                 requested: 4, reconciliation: secret)
        let report = trace.finish(mode: .quick, operation: .importing, prior: quickReport, result: stopped)
        try check(report, cancel ? .cancelled : .stopped)
        precondition(report.action?.slowestItems.count == 5 && report.action?.failedOrUnconfirmed == 1)
        precondition(report.action?.unattempted == 2 && report.action?.stopCode == (cancel ? .cancelled : .resourceTimeout))
    }
    print("PASS: diagnostic JSON, Quick/Deep, missing vs zero, timings, issue and timeout codes, bulk 65/64, cancellation and sentinel redaction")
}

private func modeTests(_ backup: Backup, _ summary: Summary, _ parent: URL, _ png: Data) async throws {
    let noop: ProgressUpdate = { _, _, _ in }
    let base = parent.appendingPathComponent("mode-test")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    let ledger = try Ledger(parent: base, outside: backup.root)
    let store = MockPhotos()
    store.originals["known"] = png
    let photo = summary.items[0]
    let pair = summary.items[2]
    let single = Item(id: "component", originals: pair.originals.filter(\.video))
    let pairing = UUID()
    var stages = 0
    var revision = 0
    let worker = SyncSession(store: store, ledger: ledger, stage: { file, url in
        stages += 1
        let data = file.name.hasSuffix(".PNG") && revision == 0 ? png : Data("\(file.name)-\(revision)".utf8)
        return Staged(file: file, url: url, signature: Signature(hash: fingerprint(data), pairingID: pairing, capture: nil))
    }, version: { files, _ in files.map(\.id).joined() + "-\(revision)" })
    func scan(_ mode: ImportMode, _ items: [Item]) async throws -> SyncPlan {
        stages = 0
        return try await worker.preflight(items, edits: false, mode: mode, metadata: backup.favourites, progress: noop)
    }
    func requiresDeep() async throws {
        do { _ = try await scan(.quick, [photo]); fatalError() } catch SyncError.needsDeep {}
    }
    try await requiresDeep()
    precondition(store.scans == 0)
    let first = try await scan(.deep, [photo, pair])
    precondition(stages == 3 && first.matches.count == 1 && first.ready.count == 1)
    let deep = try await scan(.deep, [photo, pair])
    let before = await store.meter.calls
    precondition(before == 1 && stages == 3 && deep.reusedResources == 0 && deep.reusedSources == 0)
    let quick = try await scan(.quick, [photo, pair, pair, single])
    precondition(quick.matches.isEmpty && quick.existing == 1 && quick.reusedSources == 1)
    precondition(quick.ready.count == 1 && quick.repeated == 1 && quick.issues.count == 1)
    let result = await worker.confirm(firstFive: false, progress: noop)
    precondition(result.verified == 1 && store.inserts.first?.favourite == true && stages == 7)
    let repeated = try await scan(.quick, [photo, pair, single])
    precondition(repeated.existing == 2 && repeated.ready.isEmpty && repeated.issues.count == 1 && stages == 1)
    let unchanged = try await scan(.quick, [photo, pair])
    precondition(unchanged.reusedSources == 2 && stages == 0)
    revision += 1
    let changed = try await scan(.quick, [photo])
    precondition(changed.ready.count == 1 && stages == 1)
    store.scope = Data([2])
    let invalid = await worker.confirm(firstFive: true, progress: noop)
    precondition(invalid.verified == 0 && invalid.stopped == SyncError.needsDeep.rawValue)
    try await requiresDeep()
    store.scope = Data([1])
    _ = try await scan(.quick, [photo])
    revision += 1
    let stale = await worker.confirm(firstFive: true, progress: noop)
    precondition(stale.stopped == SyncError.sourceChanged.rawValue && store.inserts.count == 1)
    revision = 0
    try ledger.save(quick.ready[0].identity, asset: "")
    try ledger.save(fingerprint(png), asset: "other-library")
    let held = try await scan(.quick, [photo, pair, single])
    precondition(held.ready.isEmpty && held.issues.count == 3 && held.existing == 0)
    store.expired = true
    try await requiresDeep()
    store.expired = false
    let after = await store.meter.calls
    precondition(store.scans == 2 && store.validations == 2 && store.reconciliations == 0 && after == before)
    let cancelled = await worker.confirm(firstFive: true, progress: noop)
    precondition(cancelled.stopped == SyncError.changed.rawValue)
    try ledger.publish(ScanCache(cursor: store.scope))
    try await requiresDeep()
    precondition(store.scans == 2)
    print("PASS: two Deep runs each read 1 Photos resource and staged 3 files; Quick through commit and repeats: 0 scans, 0 media reads, 0 candidate rechecks, 0 unchanged stages; Live overlap, pending, scope, expiry and stale plans")
    for i in 1..<14000 { store.originals["id\(i)"] = Data("large-\(i)".utf8) }
    _ = try await scan(.deep, [photo])
    let largeCalls = await store.meter.calls
    let scans = store.scans
    let largeQuick = try await scan(.quick, [photo])
    let finalCalls = await store.meter.calls
    precondition(largeCalls == 14000 && scans == store.scans && finalCalls == largeCalls)
    precondition(largeQuick.ready.isEmpty && stages == 0)
    print("PASS: actual modes on 14k assets: Deep \(largeCalls) reads, Quick \(finalCalls - largeCalls) reads")
}

private func recoveryTests(_ backup: Backup, _ summary: Summary, _ parent: URL, _ png: Data) async throws {
    let noop: ProgressUpdate = { _, _, _ in }
    let base = parent.appendingPathComponent("recovery")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    let ledger = try Ledger(parent: base, outside: backup.root)
    let store = MockPhotos()
    let worker = SyncSession(store: store, ledger: ledger, stage: backup.stage, version: backup.sourceVersion)
    let photo = summary.items[0]
    let plan = try await worker.preflight([photo], edits: false, metadata: backup.favourites, progress: noop)
    precondition(plan.ready.first?.favourite == true && plan.matches.isEmpty)
    let added = await worker.confirm(firstFive: true, progress: noop)
    precondition(added.verified == 1 && store.inserts.first?.favourite == true && store.marked.isEmpty)
    let hash = fingerprint(png)
    guard let asset = try ledger.lookup(hash) else { fatalError() }
    store.library.baseline[asset] = OriginalEvidence(kind: "Photo", hashes: [hash], alternates: [])
    func scan() async throws -> SyncPlan {
        try await worker.preflight([photo], edits: false, metadata: backup.favourites, progress: noop)
    }
    let existing = try await scan()
    precondition(existing.ready.isEmpty && existing.matches.count == 1 && store.marked.isEmpty)
    _ = try await worker.confirmFavourites(progress: noop)
    let receipt = try ledger.lookup(hash)
    precondition(store.marked == [asset] && receipt == asset)
    do { _ = try await worker.confirmFavourites(progress: noop); fatalError() } catch SyncError.changed {}
    store.library.favourites.insert(asset)
    let already = try await scan()
    precondition(already.matches.isEmpty && already.alreadyFavourite == 1)
    store.library.favourites.removeAll()
    store.library.shared.insert(hash)
    let ambiguous = try await scan()
    precondition(ambiguous.matches.isEmpty && ambiguous.skippedFavourites == 1)
    store.library.shared.removeAll()
    _ = try await scan()
    store.unreadable.insert(asset)
    _ = try await worker.confirmFavourites(progress: noop)
    store.unreadable.removeAll()
    _ = try await scan()
    store.stale = true
    do { _ = try await worker.confirmFavourites(progress: noop); fatalError() } catch SyncError.changed {}
    store.stale = false
    _ = try await scan()
    do {
        _ = try await Task {
            try await worker.confirmFavourites { _,_,_ in withUnsafeCurrentTask { $0?.cancel() } }
        }.value
        fatalError()
    } catch is CancellationError {
        precondition(store.marked == [asset])
    }
    try ledger.save(hash, asset: "")
    let pending = try await scan()
    precondition(pending.matches.isEmpty && pending.skippedFavourites == 1)

    let pair = summary.items[2]
    let pairingID = UUID()
    let live = SyncSession(store: store, ledger: ledger, stage: { file, url in
        Staged(file: file, url: url, signature: Signature(hash: fingerprint(Data(file.name.utf8)),
                                                         pairingID: pairingID, capture: nil))
    })
    let hashes = pair.originals.sorted { !$0.video && $1.video }.map { fingerprint(Data($0.name.utf8)) }
    store.library.assets.insert("live")
    store.library.baseline["live"] = OriginalEvidence(kind: "Live Photo", hashes: hashes, alternates: [])
    store.library.exact[hashes.joined(separator: ":")] = "live"
    let livePlan = try await live.preflight([pair], edits: false, metadata: backup.favourites, progress: noop)
    precondition(livePlan.matches.count == 1 && livePlan.ready.isEmpty)
    store.changedEvidence = OriginalEvidence(kind: "Live Photo", hashes: [hashes[0], hash], alternates: [])
    _ = try await live.confirmFavourites(progress: noop)
    precondition(store.marked == [asset])
    store.changedEvidence = nil
    _ = try await live.preflight([pair], edits: false, metadata: backup.favourites, progress: noop)
    _ = try await live.confirmFavourites(progress: noop)
    precondition(store.marked == [asset, "live"])

    let problems = try await worker.preflight([summary.items[4]], edits: false, progress: noop)
    precondition(problems.ready.isEmpty && problems.inspections.count == 2)
    let export = try await backup.exportProblems(problems.inspections, to: base, ledger: ledger, progress: noop)
    let report = try String(contentsOf: export.url.appendingPathComponent("Report.txt"), encoding: .utf8)
    precondition(export.verified == 1 && export.failed == 1 && report.contains("Unavailable") && report.contains("Saved"))
    let files = try FileManager.default.contentsOfDirectory(atPath: export.url.path)
    guard let name = files.first(where: { $0.hasSuffix("IMG_0005.JPG") }) else { fatalError() }
    let original = try readLocal(export.url.appendingPathComponent(name))
    precondition(original == Data("IMG_0005.JPG".utf8) && files.count == 2)
    let repeated = try await backup.exportProblems(problems.inspections, to: base, ledger: ledger, progress: noop)
    precondition(repeated.url != export.url)
    do {
        _ = try await backup.exportProblems(problems.inspections, to: backup.root, ledger: ledger, progress: noop)
        fatalError()
    } catch Problem.destination {}
    print("PASS: verified issue-only inspection, unique folders, zero-ready favourites, pending, ambiguous, stale, cancellation and both Live components")
}

private func batchTests() async throws {
    let chunk = Data(repeating: 3, count: 1 << 20)
    let ids = Set((0..<12060).map { "background-\($0)" })
    let original = OriginalEvidence(kind: "Photo", hashes: [fingerprint(chunk)], alternates: [])
    let baseline = Dictionary(uniqueKeysWithValues: ids.map { ($0, original) })
    var batch = BatchChanges()
    var checks = CandidateChecks()
    var calls = 0
    var bytes = 0
    var cursor = 0
    let own: Set<String> = ["mine"]
    let burst = AssetChanges(inserted: own, updated: ids)
    for i in 0..<128 {
        cursor = try await checks.validate(from: cursor, own: own, baseline: baseline,
            hashes: [fingerprint(Data("candidate-\(i)".utf8))], staged: { [] }, fetch: { n in
                let changes = n == 0 ? burst : AssetChanges()
                return (n + 1, try batch.classify(changes, own: own, baseline: baseline,
                                                  metadataOnly: n == 0 ? ids : []))
            }, read: { _, keys in
                calls += 1
                bytes += chunk.count
                var stream = ComponentStream()
                return [stream.receive(chunk, against: keys) ?? .full(original.hashes[0])]
            })
    }
    let report = try batch.report(final: AssetChanges(), own: own)
    precondition(report != nil && calls == 0 && bytes == 0 && cursor == 128 && batch.metadataChecks == 12060)
    print("PASS: 12,060 metadata-only changes, 128 candidates, 1 MiB chunks: \(calls) resource calls, \(bytes) bytes")
    var unknown = BatchChanges()
    do {
        _ = try unknown.classify(burst, own: own, baseline: baseline, metadataOnly: [])
        fatalError()
    } catch SyncError.bulkChange {}
    let id = "background-1"
    let dirty = AssetChanges(updated: [id])
    let target = try batch.classify(dirty, own: own, baseline: baseline, metadataOnly: [])
    precondition(target.updated == [id])
    let late = try batch.classify(dirty, own: own, baseline: baseline, metadataOnly: [id])
    precondition(late.updated == [id])
    do {
        _ = try await checks.validate(from: cursor, own: own, baseline: baseline,
            hashes: Set(original.hashes), staged: { [fingerprint(chunk.prefix(PrefixProbe.size))] },
            fetch: { ($0 + 1, target) }, read: { _, keys in
                var stream = ComponentStream()
                precondition(stream.receive(chunk, against: keys) == nil)
                return [stream.finish(success: true)!]
            })
        fatalError()
    } catch SyncError.overlap {}
    let warning = try batch.report(final: dirty, own: own)
    precondition(warning?.contains("not fully reverified") == true)
    for changes in [AssetChanges(inserted: ["outside"]), AssetChanges(deleted: own)] {
        do { _ = try batch.report(final: changes, own: own); fatalError() }
        catch SyncError.outsideChange {}
    }
    print("PASS: ambiguous bulk stop, targeted conflict, late observation, final reconciliation and external changes")
}

private func candidateCheckTests() async throws {
    let large = Data(repeating: 4, count: 8 << 20)
    let small = Data(repeating: 7, count: 128 << 10)
    let ids = Set((0..<16).map { "movie\($0)" })
    let movie = OriginalEvidence(kind: "Video", hashes: [fingerprint(large)], alternates: [])
    let baseline = Dictionary(uniqueKeysWithValues: ids.map { ($0, movie) })
    var bytes = 0
    func stream(_ data: Data, _ keys: Set<String>?) throws -> ComponentCheck {
        var stream = ComponentStream()
        for offset in stride(from: 0, to: data.count, by: 16384) {
            try Task.checkCancellation()
            let chunk = data[offset..<min(offset + 16384, data.count)]
            bytes += chunk.count
            if let result = stream.receive(chunk, against: keys) { return result }
        }
        guard let result = stream.finish(success: true) else { throw SyncError.originalChanged }
        return result
    }
    for _ in ids { _ = try stream(large, nil) }
    let before = bytes
    bytes = 0
    var overlay = CandidateChecks()
    let smallKey = fingerprint(small.prefix(PrefixProbe.size))
    let bigKey = fingerprint(large.prefix(PrefixProbe.size))
    let smallHash = fingerprint(small)
    let bigHash = fingerprint(large)
    let cursor = try await overlay.validate(from: 0, own: ["mine"], baseline: baseline,
        hashes: [smallHash], staged: { [smallKey] }, fetch: { n in
            (n + 1, n == 0 ? AssetChanges(inserted: ["mine"], updated: ids) : AssetChanges())
        }, read: { _, keys in [try stream(large, keys)] })
    precondition(cursor == 2 && bytes == ids.count * PrefixProbe.size && before == 128 * bytes)
    print("PASS: 128 KiB candidate vs 16 updated movies: \(before) -> \(bytes) bytes")
    _ = try await overlay.validate(from: cursor, own: [], baseline: baseline, hashes: [smallHash],
        staged: { [smallKey] }, fetch: { ($0, AssetChanges()) }, read: { _, _ in fatalError() })
    bytes = 0
    do {
        _ = try await overlay.validate(from: cursor, own: [], baseline: baseline, hashes: [smallHash, bigHash],
            staged: { [smallKey, bigKey] }, fetch: { ($0, AssetChanges()) },
            read: { _, keys in [try stream(large, keys)] })
        fatalError()
    } catch SyncError.overlap {}
    precondition(bytes == large.count)
    let pair = OriginalEvidence(kind: "Live Photo", hashes: ["first", "second"], alternates: ["raw"])
    for collision in 0..<3 {
        var checks = CandidateChecks()
        do {
            _ = try await checks.validate(from: 0, own: [], baseline: ["live": pair], hashes: [smallHash],
                staged: { [smallKey] }, fetch: { ($0 + 1, AssetChanges(updated: ["live"])) },
                read: { _, keys in try (0..<3).map { try stream($0 == collision ? small : large, keys) } })
            fatalError()
        } catch SyncError.overlap {}
    }
    var shared = small
    shared[shared.count - 1] ^= 1
    var checks = CandidateChecks()
    let end = try await checks.validate(from: 0, own: [], baseline: ["photo": movie], hashes: [smallHash],
        staged: { [smallKey] }, fetch: { ($0 + 1, $0 == 0 ? AssetChanges(updated: ["photo"]) : AssetChanges()) },
        read: { _, keys in [try stream(shared, keys)] })
    do {
        _ = try await checks.validate(from: end, own: [], baseline: [:], hashes: [fingerprint(shared)],
            staged: { [smallKey] }, fetch: { ($0, AssetChanges()) }, read: { _, _ in fatalError() })
        fatalError()
    } catch SyncError.overlap {}
    let cancel = Task {
        var pending = CandidateChecks()
        return try await pending.validate(from: 0, own: [], baseline: baseline, hashes: [smallHash],
            staged: { [smallKey] }, fetch: { ($0 + 1, AssetChanges(updated: ids)) }, read: { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return [.prefix(bigKey)]
            })
    }
    do { _ = try await cancel.value; fatalError() } catch is CancellationError {}
    print("PASS: deferred later match, shared prefix with different tail, Live and alternate overlap, cancellation")
}

private func validationBurstTests() async throws {
    let status = ImportStatus()
    let original = OriginalEvidence(kind: "Photo", hashes: ["same"], alternates: [])
    let ids = Set((0..<300).map { "updated\($0)" })
    let baseline = Dictionary(uniqueKeysWithValues: ids.map { ($0, original) })
    status.begin("candidate.heic")
    status.advance(999)
    status.phase("Checking Photos for changes")
    try await ImportStatus.$current.withValue(status) {
        let end = try await AssetChanges.validatedCursor(from: 0, own: [], baseline: baseline, fetch: { cursor in
            var delta = AssetChanges()
            if cursor == 0 {
                delta.updated.formUnion(ids)
                delta.updated.formUnion(ids)
            } else if cursor == 1 { delta.updated.insert("updated0") }
            return (cursor + 1, delta)
        }, reread: { _ in
            for _ in 0..<2 {
                status.startResource()
                status.advance(2_800_000)
            }
            return original
        })
        let state = status.snapshot
        precondition(end == 3 && state.checked == 301 && state.total == 301 && state.pass == 2)
        precondition(state.resources == 602 && state.bytes == 1_685_600_000 && state.validationStart != nil)
        precondition(state.item == "candidate.heic")
        status.begin("next.heic")
        precondition(status.snapshot.bytes == 0 && status.snapshot.checked == 0)
        do {
            _ = try await AssetChanges.validatedCursor(from: 0, own: [], baseline: baseline,
                fetch: { ($0 + 1, AssetChanges(updated: ["updated0"])) },
                reread: { _ in original })
            fatalError()
        } catch SyncError.busyLibrary {}
        precondition(status.snapshot.checked == 3)
    }
    print("PASS: 300-asset burst + one new update, 602 cumulative resources, 1,685,600,000 bytes; continuous changes stop before write")
}

private func readWaitTests() async throws {
    let stalled = ReadWait<Int>(.resourceTimeout)
    let cancelled = ImportStatus()
    do {
        _ = try await stalled.wait {
            stalled.check(at: .now + .seconds(61))
            return { cancelled.advance(1) }
        }
        fatalError()
    } catch SyncError.resourceTimeout {}
    stalled.finish(.success(9))
    precondition(!stalled.pulse() && cancelled.snapshot.bytes == 1)

    let slow = ReadWait<Int>(.resourceTimeout)
    let value = try await slow.wait {
        let start = ContinuousClock.now
        for i in 1...10 {
            let now = start + .seconds(30 * i)
            slow.check(at: now)
            precondition(slow.pulse(at: now))
        }
        slow.finish(.success(42))
        slow.finish(.failure(SyncError.resourceTimeout))
        return { fatalError("Successful read cancelled") }
    }
    precondition(value == 42)
    let read = ReadWait<Int>(.metadataTimeout)
    let (started, signal) = AsyncStream<Void>.makeStream()
    let task = Task {
        try await read.wait {
            signal.yield(())
            return { cancelled.advance(1) }
        }
    }
    for await _ in started { break }
    task.cancel()
    do { _ = try await task.value; fatalError() } catch is CancellationError {}
    read.finish(.success(1))
    precondition(!read.pulse() && cancelled.snapshot.bytes == 2)
    print("PASS: stalled read, 300s progressing read, cancellation without provider completion and late callbacks")
}

private enum CacheTests {
    static func run(backup: Backup, item: Item, parent: URL, png: Data) async throws {
        let base = parent.appendingPathComponent("cache-test")
        let folder = base.appendingPathComponent("local.photoextractor.macos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = folder.appendingPathComponent("sync.sqlite")
        func sql(_ statement: String) throws {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            guard sqlite3_open(database.path, &db) == SQLITE_OK,
                  sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw SyncError.storage }
        }
        try sql("""
            CREATE TABLE imports(identity TEXT PRIMARY KEY, asset TEXT NOT NULL);
            INSERT INTO imports VALUES ('completed','old'), ('pending','');
            """)
        let store = MockPhotos()
        let noop: ProgressUpdate = { _, _, _ in }
        let file = item.originals[0]
        let version = backup.sourceVersion([file], edited: false)
        precondition(version != nil && version != backup.sourceVersion([file], edited: true))
        let parts = [file, file]
        precondition(version != backup.sourceVersion(parts, edited: false))
        var reads = 0
        let counted: StageMedia = { media, url in
            reads += 1
            return try await backup.stage(media, at: url)
        }
        store.originals["original"] = png
        for i in 1...8 { store.originals["asset\(i)"] = Data(repeating: UInt8(i), count: 1 << 20) }
        func scan(full: Bool = false, _ progress: @escaping ProgressUpdate = { _, _, _ in }) async throws -> SyncPlan {
            reads = 0
            let ledger = try Ledger(parent: base, outside: backup.root)
            let worker = SyncSession(store: store, ledger: ledger, stage: counted, version: backup.sourceVersion)
            return try await worker.compare([item], edits: false, previous: full ? ScanCache() : ledger.snapshot(),
                                            mode: .deep, progress: progress)
        }
        let cold = try await scan()
        let coldBytes = store.bytes
        precondition(reads == 1 && cold.existing == 1 && cold.reusedResources == 0)
        let warm = try await scan()
        precondition(reads == 0 && warm.reusedSources == 1 && warm.existing == 1)
        precondition(store.bytes == 0 && warm.reusedResources == 9)
        print("PASS: reopened database, Photos bytes \(coldBytes) -> \(store.bytes), backup stages 1 -> \(reads)")
        let forced = try await scan(full: true)
        precondition(reads == 1 && store.bytes == coldBytes && forced.existing == warm.existing)
        precondition(forced.reusedResources == 0 && forced.reusedSources == 0)
        do {
            let ledger = try Ledger(parent: base, outside: backup.root)
            let completed = try ledger.lookup("completed")
            let pending = try ledger.lookup("pending")
            precondition(completed == "old" && pending == "")
            do { _ = try Ledger(parent: base, outside: backup.root); fatalError() }
            catch SyncError.busy {}
            try ledger.save(fingerprint(png), asset: "original")
        }
        store.changed = ["asset1"]
        store.originals["asset1"]?[99999] = 99
        let updated = try await scan()
        precondition(updated.reusedResources == 8 && store.bytes == 1 << 20)
        store.changed = []
        store.originals["asset2"]?[0] = 99
        store.versions["asset2"] = "2"
        let differentVersion = try await scan()
        precondition(differentVersion.reusedResources == 8)
        store.unreadable = ["original", "asset1"]
        let residencyUnknown = try await scan()
        precondition(residencyUnknown.reusedResources == 9 && residencyUnknown.ready.isEmpty)
        let unavailable = try await scan(full: true)
        precondition(unavailable.unavailable == 2 && unavailable.ready.isEmpty && reads == 1)
        precondition(unavailable.issues.first?.contains(SyncError.inaccessible.rawValue) == true)
        store.originals.removeValue(forKey: "original")
        store.unreadable = []
        let removed = try await scan()
        precondition(removed.issues.first?.contains(SyncError.pending.rawValue) == true && reads == 1)
        store.scope = Data([2])
        do {
            _ = try await Task {
                try await scan { label, _, _ in
                    if label == "Saving verified comparisons" { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }.value
            fatalError()
        } catch is CancellationError {}
        let switched = try await scan()
        precondition(switched.reusedResources == 0 && store.bytes == 8 << 20)
        try sql("UPDATE preflight_v1 SET snapshot='damaged'; INSERT INTO imports VALUES('legacy','still writable');")
        do {
            let invalid = try Ledger(parent: base, outside: backup.root)
            let worker = SyncSession(store: store, ledger: invalid, stage: counted)
            let scans = store.scans
            do { _ = try await worker.preflight([item], edits: false, mode: .quick, progress: noop); fatalError() }
            catch SyncError.needsDeep { precondition(store.scans == scans) }
        }
        let rebuilt = try await scan()
        precondition(rebuilt.reusedResources == 0)
        let ledger = try Ledger(parent: base, outside: backup.root)
        let legacy = try ledger.lookup("legacy")
        precondition(legacy == "still writable")
        let worker = SyncSession(store: store, ledger: ledger, stage: counted, version: backup.sourceVersion)
        store.originals["original"] = png
        let target = backup.root.appendingPathComponent(String(file.id.prefix(2))).appendingPathComponent(file.id)
        let original = try readLocal(target)
        var changed = original
        changed[0] ^= 1
        try changed.write(to: target)
        let damaged = try await worker.preflight([item], edits: false, progress: noop)
        precondition(damaged.existing == 0 && damaged.issues.count == 1 && damaged.reusedSources == 0)
        try original.write(to: target)
        print("PASS: old receipts, lock, updates, version mismatch, inaccessible and missing assets, cancelled snapshot, library scope, corrupt cache and same-size source change")
        try await pairedChecks(ledger)
        try await liveCache()
        try await largeScan(ledger)
    }

    private static func liveCache() async throws {
        let still = fingerprint(Data([1]))
        let movie = fingerprint(Data([2]))
        let pair = OriginalEvidence(kind: "Live Photo", hashes: [still, movie], alternates: [])
        let partial = OriginalEvidence(kind: "Live Photo", hashes: [still], alternates: [])
        func scan(_ cache: ScanCache, changed: Bool, result: OriginalEvidence) async throws -> LibraryIndex {
            try await PhotoScan.run(count: 1, previous: cache, cursor: Data([1]),
                                    changes: { _ in changed ? ["live"] : [] }, asset: { _ in
                ScanAsset(id: "live", kind: "Live Photo", version: "1") {
                    AssetRead(evidence: result, complete: result.valid, names: ["still.heic"])
                }
            }, progress: { _, _, _ in })
        }
        let cold = try await scan(ScanCache(), changed: false, result: pair)
        let saved = ScanCache(resources: cold.resources, cursor: cold.cursor)
        let warm = try await scan(saved, changed: false, result: partial)
        precondition(warm.reused == 2 && warm.exact == cold.exact)
        let missing = try await scan(saved, changed: true, result: partial)
        precondition(missing.resources.isEmpty && missing.exact.isEmpty && missing.components == [still])
        precondition(missing.unavailable.contains("still.heic") && missing.unreadable == 1)
        var incomplete = saved
        incomplete.resources = saved.resources.mapValues { _ in partial }
        let fresh = try await scan(incomplete, changed: false, result: pair)
        precondition(fresh.reused == 0 && fresh.exact == cold.exact)
        print("PASS: warm Live identity, missing component held, incomplete cached pair fully rechecked")
    }

    private static func largeScan(_ ledger: Ledger) async throws {
        let store = MockPhotos()
        for i in 0..<14000 { store.originals["id\(i)"] = Data("synthetic-\(i)".utf8) }
        let worker = SyncSession(store: store, ledger: ledger, stage: { _, _ in fatalError() })
        func check(_ mode: String, expected: Int, full: Bool = false) async throws {
            var events = 0
            var last = -1
            let start = ContinuousClock.now
            let result = try await worker.compare([], edits: false, previous: full ? ScanCache() : ledger.snapshot(),
                                                  mode: .deep) { label, n, total in
                events += 1
                if label.hasPrefix("Checking Photos") {
                    precondition(total == 14000 && n > last)
                    last = n
                }
            }
            let calls = await store.meter.calls
            let peak = await store.meter.peak
            precondition(last == 14000 && calls == expected && result.reusedResources == 14000 - expected)
            precondition(peak <= 4 && (expected != 14000 || peak == 4))
            print("14k \(mode): \(calls) calls/misses, \(result.reusedResources) hits, \(events) UI events, peak \(peak), \(start.duration(to: .now))")
        }
        try await check("cold", expected: 14000, full: true)
        let cold = store.lastIndex.exact
        try await check("warm", expected: 0)
        precondition(store.lastIndex.exact == cold)
        store.originals.removeValue(forKey: "id0")
        store.originals["new"] = Data("new".utf8)
        for i in 1...20 {
            store.originals["id\(i)"] = Data("changed-\(i)".utf8)
            store.changed.insert("id\(i)")
        }
        store.changed.formUnion(["id0", "new"])
        try await check("changed", expected: 21)
        let changed = store.lastIndex.exact
        precondition(!store.lastIndex.assets.contains("id0") && changed != cold)
        store.changed = []
        try await check("full", expected: 14000, full: true)
        precondition(store.lastIndex.exact == changed)
        let pending = try ledger.lookup("pending")
        let completed = try ledger.lookup("completed")
        precondition(pending == "" && completed == "old")
        store.expired = true
        try await check("expired", expected: 14000)
        store.expired = false
        store.pause = true
        let task = Task {
            try await worker.preflight([], edits: false, mode: .deep) { _, n, _ in
                if n > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await task.value; fatalError() } catch is CancellationError {}
        let active = await store.meter.active
        let cancelledCalls = await store.meter.calls
        precondition(active == 0 && cancelledCalls > 0 && cancelledCalls < 14000)
        print("14k cancelled: \(cancelledCalls) calls, \(active) active after cancellation")
        store.pause = false
        try await check("after cancellation", expected: 0)
        var clock = ScanProgress()
        let start = ContinuousClock.now
        let ticks = (0...1000).filter { clock.due($0, 1000, now: start + .milliseconds($0)) }
        precondition(ticks == Array(stride(from: 0, through: 1000, by: 100)))
    }

    private static func pairedChecks(_ ledger: Ledger) async throws {
        let store = MockPhotos()
        let pair = UUID()
        var revision = 0
        var stages = 0
        let worker = SyncSession(store: store, ledger: ledger, stage: { file, url in
            stages += 1
            let changed = file.video && revision != 0
            let signature = Signature(hash: changed ? "replacement" : file.id,
                                      pairingID: changed ? nil : pair, capture: nil)
            return Staged(file: file, url: url, signature: signature)
        }, version: { files, edited in
            fingerprint(Data("\(files.map(\.id)):\(edited):\(files.count == 2 ? revision : 0)".utf8))
        })
        let still = Media(id: "still", name: "test.jpg", video: false, record: nil)
        let movie = Media(id: "movie", name: "test.mov", video: true, record: nil)
        let edit = Media(id: "edit", name: "render.jpg", video: false, record: nil)
        let item = Item(id: "group", originals: [movie, still], edits: [edit])
        let noop: ProgressUpdate = { _, _, _ in }
        let cold = try await worker.preflight([item], edits: true, progress: noop)
        precondition(cold.ready.count == 2 && stages == 3)
        let repeated = try await worker.compare([item], edits: true, previous: ledger.snapshot(), mode: .deep, progress: noop)
        precondition(repeated.ready.map(\.identity) == cold.ready.map(\.identity) && stages == 3)
        precondition(repeated.reusedSources == 2)
        let inserted = await worker.confirm(firstFive: true, progress: noop)
        precondition(inserted.verified == 2 && stages == 6)
        let warm = try await worker.compare([item], edits: true, previous: ledger.snapshot(), mode: .deep, progress: noop)
        precondition(warm.existing == 2 && warm.reusedSources == 2 && stages == 6)
        revision += 1
        let broken = try await worker.compare([item], edits: true, previous: ledger.snapshot(), mode: .deep, progress: noop)
        precondition(broken.existing == 1 && broken.reusedSources == 1 && stages == 8)
        precondition(broken.issues.first?.contains(SyncError.pair.rawValue) == true)
        let role = try await worker.preflight([Item(id: "role", originals: [edit])], edits: false, progress: noop)
        precondition(role.existing == 1 && role.reusedSources == 0 && stages == 9)
        print("PASS: confirmed pair and render reused, changed movie invalidates both parts, changed edit role rechecked")
    }
}

private func runSyncTests(backup: Backup, summary: Summary, parent: URL, png: Data) async throws {
    let noop: ProgressUpdate = { _, _, _ in }
    let store = MockPhotos()
    let pair = UUID()
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let fake: StageMedia = { file, url in
        if file.id == "oversize" { throw SyncError.large }
        let bytes = Data(file.id.utf8)
        try bytes.write(to: url, options: .withoutOverwriting)
        let signature = Signature(hash: file.id, pairingID: file.id.hasPrefix("pair") ? pair : nil, capture: date)
        return Staged(file: file, url: url, signature: signature)
    }
    func file(_ id: String, movie: Bool = false) -> Media {
        Media(id: id, name: id + (movie ? ".mov" : ".jpg"), video: movie, record: nil)
    }
    func one(_ id: String) -> Item { Item(id: id, originals: [file(id)]) }
    let live = Item(id: "live", originals: [file("pairMovie", movie: true), file("pairPhoto")])
    let wrong = Item(id: "wrong", originals: [file("nonpair"), file("pairMovie", movie: true)])
    let edited = Item(id: "edited", originals: [file("original")], edits: [file("render")])
    let items = [live, edited, wrong, one("oversize"), one("known"), one("cloud"), one("original")] +
        (1...5).map { one("new\($0)") }
    let staging = parent.appendingPathComponent("local.photoextractor.macos/SyncStage")
    do {
        let ledger = try Ledger(parent: parent, outside: backup.root)
        let worker = SyncSession(store: store, ledger: ledger, stage: backup.stage)
        let plan = try await worker.preflight([summary.items[0]], edits: false, progress: noop)
        let digest = Data(SHA256.hash(data: png)).base64EncodedString()
        precondition(plan.ready.first?.identity == digest && store.inserts.isEmpty)
        store.expected = png
        let result = await worker.confirm(firstFive: true, progress: noop)
        precondition(result.verified == 1 && result.failed.isEmpty)
        store.expected = nil
        let empty = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        precondition(empty.isEmpty)
        try Data([0]).write(to: staging.appendingPathComponent("abandoned"))
    }
    let ledger = try Ledger(parent: parent, outside: backup.root)
    precondition(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("abandoned").path))
    let prior = try ledger.lookup(Data(SHA256.hash(data: png)).base64EncodedString())
    precondition(prior.map(store.library.assets.contains) == true)
    let worker = SyncSession(store: store, ledger: ledger, stage: fake)
    store.authorized = false
    do { _ = try await worker.preflight(items, edits: true, progress: noop); fatalError() }
    catch SyncError.denied {}
    precondition(store.scans == 1 && store.inserts.count == 1)
    store.authorized = true
    let siblings = Item(id: "siblings", originals: [file("raw"), file("jpeg")], edits: [file("edited")])
    let originals = try await worker.preflight([siblings], edits: false, progress: noop)
    precondition(originals.ready.count == 2 && originals.ready.allSatisfy { !$0.edited })
    store.library.exact["known"] = "existing"
    store.library.assets.insert("existing")
    store.library.unavailable.insert("cloud.jpg")
    let plan = try await worker.preflight(items, edits: true, progress: noop)
    precondition(plan.ready.count == 8 && plan.repeated == 1 && plan.existing == 1 && plan.issues.count == 3)
    precondition(plan.ready[0].kind == "Live Photo" && plan.ready[0].files[1].video)
    precondition(plan.ready[2].edited && plan.ready[2].date == date)
    let first = await worker.confirm(firstFive: true, progress: noop)
    precondition(first.verified == 5 && store.inserts.count == 6)
    let replay = await worker.confirm(firstFive: false, progress: noop)
    precondition(replay.verified == 0 && replay.stopped != nil)
    let rest = try await worker.preflight(items, edits: true, progress: noop)
    precondition(rest.ready.count == 3 && rest.existing == 7)
    store.rejected.insert("new4")
    let partial = await worker.confirm(firstFive: false, progress: noop)
    precondition(partial.verified == 2 && partial.failed.count == 1)
    store.rejected.removeAll()
    let retry = try await worker.preflight(items, edits: true, progress: noop)
    precondition(retry.ready.map(\.identity) == ["new4"])
    store.interruptAfterCommit = true
    let interrupted = await worker.confirm(firstFive: false, progress: noop)
    precondition(interrupted.verified == 0 && interrupted.stopped != nil)
    let intent = try ledger.lookup("new4")
    precondition(intent == "")
    store.interruptAfterCommit = false
    let again = try await worker.preflight(items, edits: true, progress: noop)
    precondition(again.ready.isEmpty)
    let moved = Item(id: "different-backup", originals: [file("new4")])
    let overlap = try await worker.preflight([moved], edits: false, progress: noop)
    precondition(overlap.existing == 1 && overlap.ready.isEmpty)
    store.library.exact.removeValue(forKey: "new4")
    store.library.components.remove("new4")
    let missing = try await worker.preflight([moved], edits: false, progress: noop)
    precondition(missing.ready.isEmpty && missing.issues.first?.contains(SyncError.pending.rawValue) == true)
    let single = try await worker.preflight([one("cancel"), one("later")], edits: false, progress: noop)
    precondition(single.ready.count == 2)
    let cancel = await Task {
        await worker.confirm(firstFive: false) { _, n, _ in
            if n == 2 { withUnsafeCurrentTask { $0?.cancel() } }
        }
    }.value
    precondition(cancel.verified == 1 && cancel.stopped != nil)
    let resume = try await worker.preflight([one("cancel"), one("later")], edits: false, progress: noop)
    precondition(resume.ready.map(\.identity) == ["later"])
    store.stale = true
    let stale = await worker.confirm(firstFive: false, progress: noop)
    precondition(stale.verified == 0 && stale.stopped != nil)
    store.stale = false
    let batch = (1...128).map { one("background\($0)") }
    _ = try await worker.preflight(batch, edits: false, progress: noop)
    let known = OriginalEvidence(kind: "Live Photo", hashes: ["still", "movie"], alternates: ["alternate"])
    var current: OriginalEvidence? = known
    var checks = 0
    var cursor = 0
    store.validateUpdates = {
        cursor = try await AssetChanges.validatedCursor(from: cursor, own: ["mine"], baseline: ["other": known],
            fetch: { start in
                (start + 1, start.isMultiple(of: 2) ?
                    AssetChanges(inserted: ["mine"], updated: ["other"]) : AssetChanges())
            }, reread: { id in
                precondition(id == "other")
                checks += 1
                return current
            })
    }
    var progress = [Int]()
    store.finalCheck = { throw SyncError.history }
    let long = await worker.confirm(firstFive: false) { label, n, total in
        precondition(label == "Importing" && total == batch.count)
        progress.append(n)
    }
    precondition(long.verified == batch.count && checks == batch.count && cursor == 2 * batch.count)
    precondition(long.reconciliation?.contains(SyncError.history.rawValue) == true)
    store.finalCheck = nil
    precondition(progress == Array(1...batch.count))
    let conflict = (1...12).map { one("conflict\($0)") }
    _ = try await worker.preflight(conflict, edits: false, progress: noop)
    let stopped = await worker.confirm(firstFive: false) { _, n, _ in
        if n == 7 { current = OriginalEvidence(kind: "Live Photo", hashes: ["still", "new"], alternates: ["alternate"]) }
    }
    let untouched = try ledger.lookup("conflict7")
    precondition(stopped.verified == 6 && stopped.stopped == SyncError.originalChanged.rawValue && untouched == nil)
    current = nil
    do { try await store.validate(); fatalError() } catch SyncError.originalChanged {}
    for change in [AssetChanges(inserted: ["outside"]), AssetChanges(deleted: ["mine"])] {
        do {
            try await change.verify(own: ["mine"], baseline: [:]) { _ in nil }
            fatalError()
        } catch SyncError.outsideChange {}
    }
    do {
        _ = try await AssetChanges.validatedCursor(from: 0, own: [], baseline: ["other": known],
            fetch: { ($0 + 1, $0 == 0 ? AssetChanges(updated: ["other"]) : AssetChanges(inserted: ["race"])) },
            reread: { _ in known })
        fatalError()
    } catch SyncError.outsideChange {}
    store.validateUpdates = nil
    let isolated = MockPhotos()
    var importing = false
    let guarded = SyncSession(store: isolated, ledger: ledger, stage: { media, url in
        if importing && media.id == "badMetadata" {
            let wait = ReadWait<Staged>(.metadataTimeout)
            return try await wait.wait {
                wait.check(at: .now + .seconds(61))
                return {}
            }
        }
        return try await fake(media, url)
    })
    _ = try await guarded.preflight([one("badMetadata"), one("nextGood")], edits: false, progress: noop)
    importing = true
    let skipped = await guarded.confirm(firstFive: false, progress: noop)
    let noIntent = try ledger.lookup("badMetadata")
    precondition(skipped.verified == 1 && skipped.failed.count == 1 && noIntent == nil)
    _ = try await guarded.preflight([one("blockedValidation")], edits: false, progress: noop)
    isolated.validateUpdates = { throw SyncError.resourceTimeout }
    let halted = await guarded.confirm(firstFive: false, progress: noop)
    precondition(halted.stopped == SyncError.resourceTimeout.rawValue && isolated.inserts.count == 1)
    isolated.validateUpdates = nil
    _ = try await guarded.preflight([one("inFlight"), one("notStarted")], edits: false, progress: noop)
    let (entered, notify) = AsyncStream<URL>.makeStream()
    let (release, resumeWrite) = AsyncStream<Void>.makeStream()
    isolated.holdWrite = { url in
        notify.yield(url)
        for await _ in release { break }
        precondition(!Task.isCancelled && FileManager.default.fileExists(atPath: url.path))
    }
    let activity = ImportStatus()
    let writing = Task {
        await ImportStatus.$current.withValue(activity) {
            await guarded.confirm(firstFive: false, progress: noop)
        }
    }
    for await url in entered {
        writing.cancel()
        let intent = try ledger.lookup("inFlight")
        precondition(intent == "" && FileManager.default.fileExists(atPath: url.path))
        precondition(activity.snapshot.item == "inFlight.jpg" && activity.snapshot.writing)
        resumeWrite.yield(())
        break
    }
    let finished = await writing.value
    let saved = try ledger.lookup("inFlight")
    let untouchedNext = try ledger.lookup("notStarted")
    precondition(finished.verified == 1 && finished.stopped == "Cancelled." && isolated.inserts.count == 2)
    precondition(saved?.isEmpty == false && untouchedNext == nil)
    print("PASS: isolated metadata timeout continued; validation timeout stopped; cancelled write kept staging, durable intent and single commit")
    print("PASS: 128 background updates with ordered progress, conflicting Live Photo, unreadable update, outside insertion/deletion and change during reread")
    let empty = try FileManager.default.contentsOfDirectory(atPath: staging.path)
    precondition(empty.isEmpty)
    print("PASS: staged encrypted PNG, permission denial, existing and uncertain matches, Live pair, edits, first five, rejection/retry, interruption, overlap, cancellation, stale plan and cleanup")
}
