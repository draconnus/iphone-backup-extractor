import SwiftUI

@MainActor
final class SyncModel: ObservableObject {
    @Published var plan: SyncPlan?
    @Published var result: SyncResult?
    @Published var message = ""
    @Published var progress = 0.0
    @Published var task: Task<Void, Never>?
    private var session: SyncSession?

    private func update(_ label: String, _ count: Int, _ total: Int) {
        message = "\(label) \(count) of \(total)"
        progress = Double(count) / Double(max(1, total))
    }

    func reset() {
        session = nil
        plan = nil
        result = nil
        message = ""
        progress = 0
    }

    func prepare(_ backup: Backup, items: [Item], edits: Bool) {
        guard task == nil else { return }
        reset()
        message = "Preparing local checks…"
        task = Task {
            defer { task = nil }
            do {
                let worker = try await Task.detached {
                    let parent = try FileManager.default.url(for: .applicationSupportDirectory,
                                                            in: .userDomainMask, appropriateFor: nil, create: false)
                    let ledger = try Ledger(parent: parent, outside: backup.root)
                    return SyncSession(store: SystemPhotos(), ledger: ledger, stage: backup.stage)
                }.value
                try Task.checkCancellation()
                plan = try await worker.preflight(items, edits: edits, unsupported: backup.inventory.unsupportedPaths,
                                                  progress: update)
                session = worker
                message = ""
            } catch { message = reason(error) }
        }
    }

    func run(firstFive: Bool) {
        guard task == nil, let session else { return }
        progress = 0
        message = "Checking destination…"
        task = Task {
            result = await session.confirm(firstFive: firstFive, progress: update)
            self.session = nil
            message = ""
            task = nil
        }
    }
}

struct SyncView: View {
    let backup: Backup
    let items: [Item]
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = SyncModel()
    @ViewState private var edits = false
    @ViewState private var firstFive = true
    @ViewState private var confirming = false
    @ViewState private var showIssues = false

    private var count: Int {
        min(firstFive ? 5 : Int.max, model.plan?.ready.count ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Sync to Photos").font(.title.bold())
                Spacer()
                Button("Done") { model.reset(); dismiss() }.disabled(model.task != nil)
            }
            Text("System Photo Library only  →  \(albumTitle)").font(.headline)
            Text("Not a separate library. iCloud Photos may upload additions and sync them to other devices. Use folder export instead for a separate library.").foregroundStyle(.orange)
            Text("Preflight needs Full Access to compare local originals. No downloads or Photos writes during preflight. It may take time and uses private temporary space for one item (up to 8 GiB per file).")
            HStack {
                Toggle("Include renders as separate assets", isOn: $edits)
                    .onChange(of: edits) { _, _ in model.reset() }
                Spacer()
                Button(model.plan == nil ? "Allow Access & Preflight" : "Preflight Again") {
                    showIssues = false
                    model.prepare(backup, items: items, edits: edits)
                }
            }.disabled(model.task != nil)
            if model.task != nil {
                HStack {
                    ProgressView(value: model.progress) { Text(model.message) }
                    Button("Cancel") { model.task?.cancel() }
                }
                Text("An in-flight Photos transaction can finish. Confirmed additions are not rolled back.")
                    .foregroundStyle(.secondary)
            } else if !model.message.isEmpty {
                Text(model.message).foregroundStyle(.red)
            }
            if let plan = model.plan {
                Text(model.result == nil ? plan.totals : "Preflight: \(plan.existing) already present • \(plan.repeated) repeated • \(plan.issues.count) issues.")
                if plan.unavailable > 0 {
                    Text("Cloud-only or unreadable items cannot be fully compared. Name/date matches are held for review. Renamed duplicates could remain.").foregroundStyle(.orange)
                }
                if let result = model.result {
                    Text(result.text).bold()
                    if !result.failed.isEmpty || !plan.issues.isEmpty {
                        List {
                            ForEach(result.failed.indices, id: \.self) { Text(result.failed[$0]).textSelection(.enabled) }
                            ForEach(plan.issues.indices, id: \.self) { Text(plan.issues[$0]).textSelection(.enabled) }
                        }
                    }
                } else if model.task == nil {
                    planView(plan)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(22).frame(width: 730, height: 630)
        .interactiveDismissDisabled(model.task != nil)
        .alert("Add \(count) items to the System Photo Library?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Add \(count) to Photos") { model.run(firstFive: firstFive) }
        } message: {
            Text("Album: \(albumTitle). Photos may sync these originals via iCloud. No existing assets will be changed or deleted. This cannot be undone by the extractor.")
        }
    }

    private func planView(_ plan: SyncPlan) -> some View {
        VStack(alignment: .leading) {
            Picker("Review", selection: $showIssues) {
                Text("Planned additions (\(count))").tag(false)
                Text("Issues (\(plan.issues.count))").tag(true)
            }.pickerStyle(.segmented)
            if showIssues {
                List(plan.issues.indices, id: \.self) { Text(plan.issues[$0]).textSelection(.enabled) }
            } else {
                List(0..<count, id: \.self) { i in
                    let item = plan.ready[i]
                    Text("\(item.kind) • \(item.label) • \(item.date?.formatted() ?? "No known date")")
                }
            }
            HStack {
                Text(plan.albumExists ? "Use existing album" : "Create album on first addition")
                Spacer()
                Picker("Scope", selection: $firstFive) {
                    Text("First 5").tag(true)
                    Text("All ready").tag(false)
                }.frame(width: 160)
                Button("Review & Add \(count)…") { confirming = true }
                    .buttonStyle(.borderedProminent).disabled(count == 0)
            }
        }
    }
}
