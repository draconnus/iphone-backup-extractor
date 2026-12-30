import Foundation
import CryptoKit

private final class MockPhotos: PhotoStore {
    var authorized = true
    var library = LibraryIndex()
    var rejected = Set<String>()
    var interruptAfterCommit = false
    var stale = false
    var inserts = [Candidate]()
    var scans = 0
    var expected: Data?

    func authorize() async throws {
        if !authorized { throw SyncError.denied }
    }
    func index(progress: ProgressUpdate) async throws -> LibraryIndex {
        scans += 1
        return library
    }
    func validate() throws {
        if stale { throw SyncError.changed }
        if !authorized { throw SyncError.denied }
    }
    func insert(_ candidate: Candidate, resources: [Staged]) async throws -> String {
        if rejected.contains(candidate.identity) { throw SyncError.rejected }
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
    let empty = try FileManager.default.contentsOfDirectory(atPath: staging.path)
    precondition(empty.isEmpty)
    print("PASS: staged encrypted PNG, permission denial, existing and uncertain matches, Live pair, edits, first five, rejection/retry, interruption, overlap, cancellation, stale plan and cleanup")
}
