import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SyncModel: ObservableObject {
    @Published var plan: SyncPlan?
    @Published var result: SyncResult?
    @Published var message = ""
    @Published var progress = 0.0
    @Published var task: Task<Void, Never>?
    @Published var activity: ImportStatus?
    @Published var cancelling = false
    @Published var exportMessage = ""
    @Published var favouriteResult: String?
    @Published private(set) var diagnostic: DiagnosticReport?
    @Published private(set) var saveStatus = ""
    private var source: Backup?
    private var session: SyncSession?

    func saveDiagnostic() {
        guard let diagnostic, task == nil, let source else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Backup Extractor Diagnostics.json"
        panel.allowedContentTypes = [.json]
        panel.message = "Save counts, timings and software versions. No filenames or media. Choose a private local folder outside the backup. Nothing is uploaded by the app."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let parent = try physicalFolder(url.deletingLastPathComponent())
            var relation = FileManager.URLRelationship.other
            try FileManager.default.getRelationship(&relation, ofDirectoryAt: source.root, toItemAt: parent)
            guard relation == .other, try parent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true,
                  !parent.pathComponents.contains(where: { $0.lowercased().hasSuffix(".photoslibrary") })
            else { throw Problem.destination }
            try diagnostic.json().write(to: parent.appendingPathComponent(url.lastPathComponent), options: .withoutOverwriting)
            saveStatus = "Diagnostic report saved."
        } catch {
            saveStatus = "Couldn’t save. Choose a new filename in a writable local folder outside the backup and Photos libraries."
        }
    }
    var inspections: [Inspection] { (plan?.inspections ?? []) + (result?.inspections ?? []) }

    private func update(_ label: String, _ count: Int, _ total: Int) {
        message = "\(label) — \(count.formatted()) of \(total.formatted())"
        progress = Double(count) / Double(max(1, total))
    }

    func reset() {
        cancelling = false
        session = nil
        exportMessage = ""
        favouriteResult = nil
        plan = nil
        result = nil
        message = ""
        progress = 0
    }

    func prepare(_ backup: Backup, items: [Item], edits: Bool, mode: ImportMode) {
        guard task == nil else { return }
        reset()
        source = backup
        saveStatus = ""
        message = "Preparing local checks…"
        task = Task {
            let metrics = Diagnostics()
            defer { task = nil }
            do {
                let worker = try await Task.detached {
                    let parent = try FileManager.default.url(for: .applicationSupportDirectory,
                                                            in: .userDomainMask, appropriateFor: nil, create: false)
                    let ledger = try Ledger(parent: parent, outside: backup.root)
                    return SyncSession(store: SystemPhotos(), ledger: ledger, stage: backup.stage,
                                       version: backup.sourceVersion)
                }.value
                try Task.checkCancellation()
                plan = try await Diagnostics.$current.withValue(metrics) {
                    try await worker.preflight(items, edits: edits, unsupported: backup.inventory.unsupportedPaths,
                                               mode: mode, unsupportedMedia: backup.inventory.unsupportedMedia,
                                               metadata: backup.favourites, progress: update)
                }
                diagnostic = metrics.finish(mode: mode, operation: .preflight)
                session = worker
                message = ""
            } catch {
                diagnostic = metrics.finish(mode: mode, operation: .preflight, error: error)
                message = reason(error)
            }
        }
    }

    func exportProblems() {
        guard task == nil, let source, !inspections.isEmpty else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        picker.prompt = "Export Problem Files"
        picker.message = "Save unencrypted files and a report in a new private folder. Files may contain locations. Desktop may sync to iCloud. Choose a non-synced folder for privacy."
        guard picker.runModal() == .OK, let folder = picker.url else { return }
        let problems = inspections
        cancelling = false
        progress = 0
        message = "Preparing export…"
        task = Task {
            defer { task = nil; message = "" }
            do {
                let ledger: Ledger
                if let session { ledger = session.ledger }
                else {
                    ledger = try await Task.detached {
                        let parent = try FileManager.default.url(for: .applicationSupportDirectory,
                            in: .userDomainMask, appropriateFor: nil, create: false)
                        return try Ledger(parent: parent, outside: source.root)
                    }.value
                }
                try Task.checkCancellation()
                let output = try await source.exportProblems(problems, to: folder, ledger: ledger, progress: update)
                exportMessage = (Task.isCancelled ? "Cancelled. " : "") +
                    "\(output.verified) saved • \(output.failed) unavailable. See Report.txt in \(output.url.path)"
            } catch { exportMessage = reason(error) + " Check the destination for a partial export." }
        }
    }

    func markFavourites() {
        guard task == nil, let session else { return }
        saveStatus = ""
        progress = 0
        cancelling = false
        message = "Checking exact matches…"
        task = Task {
            defer { self.session = nil; task = nil; message = "" }
            let metrics = Diagnostics()
            do {
                favouriteResult = try await Diagnostics.$current.withValue(metrics) {
                    try await session.confirmFavourites(progress: update)
                }
                diagnostic = metrics.finish(mode: .deep, operation: .favourites, prior: diagnostic)
            } catch {
                diagnostic = metrics.finish(mode: .deep, operation: .favourites, prior: diagnostic, error: error)
                favouriteResult = reason(error) + " Run preflight again."
            }
        }
    }

    func run(firstFive: Bool) {
        guard task == nil, let session, let mode = plan?.mode else { return }
        saveStatus = ""
        exportMessage = ""
        progress = 0
        message = "Checking destination…"
        let status = ImportStatus()
        activity = status
        cancelling = false
        task = Task {
            let metrics = Diagnostics()
            result = await Diagnostics.$current.withValue(metrics) {
                await ImportStatus.$current.withValue(status) {
                    await session.confirm(firstFive: firstFive, progress: update)
                }
            }
            diagnostic = metrics.finish(mode: mode, operation: .importing, prior: diagnostic, result: result)
            activity = nil
            self.session = nil
            message = ""
            task = nil
        }
    }
}

struct SyncView: View {
    let backup: Backup
    let items: [Item]
    @StateObject private var model = SyncModel()

    var body: some View {
        SyncSheet(device: backup.device, model: model) { edits, mode in
            model.prepare(backup, items: items, edits: edits, mode: mode)
        }
    }
}

struct SyncSheet: View {
    let device: String
    @ObservedObject var model: SyncModel
    let prepare: (Bool, ImportMode) -> Void
    @ViewState private var mode = ImportMode.deep
    @Environment(\.dismiss) private var dismiss
    @ViewState private var edits = false
    @ViewState private var firstFive = true
    @ViewState private var confirming = false
    @ViewState private var confirmingFavourites = false
    @ViewState private var showIssues = false

    private var count: Int {
        min(firstFive ? 5 : Int.max, model.plan?.ready.count ?? 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Sync to Photos", systemImage: "photo.on.rectangle")
                    .font(.title2.bold()).fixedSize().accessibilityAddTraits(.isHeader)
                Text(device).lineLimit(1).foregroundStyle(.secondary).help(device)
                Spacer()
                Button("Done") { model.reset(); dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(model.task != nil).fixedSize()
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    if model.task == nil, let report = model.diagnostic {
                        Button("Save Diagnostic Report…", systemImage: "doc.badge.arrow.up", action: model.saveDiagnostic)
                            .keyboardShortcut("s")
                            .accessibilityHint("Save the last \(report.mode.rawValue) run as local JSON without filenames or media.")
                        if !model.saveStatus.isEmpty { Text(model.saveStatus).font(.callout) }
                    }
                    if let result = model.result {
                        Text(result.text).font(.headline)
                    }
                    details
                    if let plan = model.plan, model.task == nil {
                        if !model.inspections.isEmpty {
                            Button("Export Problem Files…", systemImage: "square.and.arrow.up",
                                   action: model.exportProblems)
                            Text("Only verified files from the issues below. Skipped media may be healthy. Desktop may sync unencrypted files to iCloud.")
                                .font(.callout).foregroundStyle(.secondary)
                            if !model.exportMessage.isEmpty { Text(model.exportMessage).textSelection(.enabled) }
                        }
                        if let result = model.result {
                            LazyVStack(alignment: .leading) {
                                ForEach(result.failed.indices, id: \.self) { Text(result.failed[$0]) }
                                ForEach(plan.issues.indices, id: \.self) { Text(plan.issues[$0]) }
                            }.textSelection(.enabled)
                        } else if let outcome = model.favouriteResult {
                            Text(outcome).font(.headline).textSelection(.enabled)
                            ForEach(plan.issues.indices, id: \.self) { Text(plan.issues[$0]) }
                        } else {
                            favourites(plan)
                            planView(plan)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.vertical, 12)
            }
            .id(model.task != nil ? "progress" : model.result != nil ? "result" : model.plan != nil ? "review" : "setup")
            Divider()
            footer.padding(.horizontal, 18).padding(.vertical, 12)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 400, idealWidth: 680, minHeight: 300, idealHeight: 500)
        .interactiveDismissDisabled(model.task != nil)
        .alert("Add \(count) \(count == 1 ? "item" : "items") to the System Photo Library?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Add \(count) to Photos") { model.run(firstFive: firstFive) }
        } message: {
            Text("\(mode == .quick ? ImportMode.warning + "\n\n" : "")From \(device) to “\(albumTitle)”, including \(model.plan?.ready.prefix(count).filter { $0.favourite == true }.count ?? 0) favourites. Photos may sync additions via iCloud. No existing assets will be changed or deleted. This cannot be undone by the extractor.")
        }
        .alert("Mark up to \(model.plan?.matches.count ?? 0) existing items as favourites?", isPresented: $confirmingFavourites) {
            Button("Cancel", role: .cancel) {}
            Button("Mark as Favourites") { model.markFavourites() }
        } message: {
            Text("Only verified exact matches in the System Photo Library. iCloud Photos may sync these changes to other devices. Nothing will be added or unmarked. Preflight again before importing.")
        }
    }

    @ViewBuilder private func favourites(_ plan: SyncPlan) -> some View {
        Divider()
        Label("Backup favourites", systemImage: "heart").font(.headline)
        Text(plan.favouriteStatus)
        Text("\(plan.ready.filter { $0.favourite == true }.count) favourites among new items • \(plan.unknown) unknown originals • \(plan.alreadyFavourite) already marked • \(plan.skippedFavourites) unsafe matches excluded")
            .font(.callout).foregroundStyle(.secondary)
        if !plan.matches.isEmpty {
            DisclosureGroup("Review \(plan.matches.count) existing matches…") {
                VStack(alignment: .leading) {
                    Text("Separate from import. Photos may sync favourites via iCloud. Unavailable or changed matches will be skipped.")
                    Button("Mark as Favourites…") { confirmingFavourites = true }
                    LazyVStack(alignment: .leading) {
                        ForEach(plan.matches, id: \.asset) { Text($0.candidate.label).textSelection(.enabled) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var details: some View {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("System Photo Library", value: albumTitle).font(.headline)
                    Divider()
                    Label {
                        Text("iCloud Photos may upload additions and sync them to other devices. For a separate library, export a folder sample instead.")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }.padding(8)
            }
            if model.task == nil {
                Picker("Import mode", selection: $mode) {
                    Text("Quick").tag(ImportMode.quick)
                    Text("Deep").tag(ImportMode.deep)
                }.pickerStyle(.segmented)
                    .onChange(of: mode) { _, _ in
                        confirming = false
                        confirmingFavourites = false
                        showIssues = false
                        model.reset()
                    }
                if mode == .quick {
                    Label(ImportMode.warning, systemImage: "exclamationmark.triangle")
                    Text("Requires a completed Deep scan. Use Deep to mark existing matches as favourites.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Deep reads backup files and local Photos originals again, bypassing both comparison caches. Import receipts are retained.")
                }
            }
            if model.plan == nil {
                Text("Before you add anything").font(.headline)
                Text("Preflight needs Full Access. No downloads or Photos writes. Allow temporary space for one item (up to 8 GiB per file).")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.task != nil {
                Text("An in-flight Photos transaction can finish. Confirmed changes and saved files are not rolled back.")
                    .foregroundStyle(.secondary)
            } else if let plan = model.plan, model.result == nil, model.favouriteResult == nil {
                ViewThatFits(in: .horizontal) {
                    HStack { settings }
                    VStack(alignment: .leading) { settings }
                }
                Divider()
                Text("\(plan.ready.count) ready • \(ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file))")
                    .font(.headline)
                Text(plan.breakdown)
                if plan.mode == .quick {
                    Text("\(plan.reusedSources) backup items checked without staging. Photos contents weren’t read.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else if !model.message.isEmpty {
                Label(model.message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red).textSelection(.enabled)
            }
            if let plan = model.plan {
                Text("\(plan.existing) \(plan.mode == .quick ? "recorded" : "already present") • \(plan.repeated) repeated in backup • \(plan.issues.count) issues")
                    .foregroundStyle(.secondary)
                if plan.unavailable > 0 && plan.mode == .quick {
                    Text("The last Deep scan couldn’t fully compare \(plan.unavailable) library assets.")
                } else if plan.unavailable > 0 {
                    Label("\(plan.unavailable) cloud-only or unreadable library assets couldn’t be fully compared. Name/date matches are held for review. Renamed duplicates could remain.", systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
    }

    @ViewBuilder private var settings: some View {
        Toggle("Include renders as separate assets", isOn: $edits)
            .onChange(of: edits) { _, _ in model.reset() }
        Spacer(minLength: 0)
        HStack {
            Button(model.plan == nil ? "Allow Access & Preflight" : "Preflight Again") {
                showIssues = false
                prepare(edits, mode)
            }
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder private var footer: some View {
        if model.task != nil {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    ProgressView(value: model.progress == 0 ? nil : model.progress) { Text(model.message) }
                        .progressViewStyle(.linear).monospacedDigit()
                    Button(model.cancelling ? "Stopping…" : "Cancel") {
                        model.cancelling = true
                        model.task?.cancel()
                    }.fixedSize().disabled(model.cancelling)
                }
                if let activity = model.activity {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let state = activity.snapshot
                        let now = ContinuousClock.now
                        let elapsed = (now - state.started).components.seconds
                        let idle = (now - state.last).components.seconds
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(state.item).lineLimit(1).truncationMode(.middle).help(state.item)
                                Spacer()
                                Text("Item: \(elapsed)s").monospacedDigit().fixedSize()
                            }
                            if state.validationStart != nil {
                                Text("Photos: \(state.checked) of \(state.total) checks complete • \(state.resources) resources")
                                    .monospacedDigit()
                            } else if state.metadataChecks > 0 {
                                Text("Batch: \(state.metadataChecks) metadata-only updates checked")
                                    .monospacedDigit()
                            }
                            HStack {
                                if let start = state.validationStart {
                                    Text("Recheck: \((now - start).components.seconds)s • Pass \(state.pass)").monospacedDigit()
                                } else { Text(state.phase) }
                                Spacer()
                                if state.bytes > 0 {
                                    Text(ByteCountFormatter.string(fromByteCount: state.bytes, countStyle: .file))
                                }
                            }
                            if state.writing && (idle >= 15 || model.cancelling) {
                                Text("Waiting for Photos or its receipt. Keep the app open. Don’t retry.")
                            } else if idle >= 15 {
                                Text("No progress for \(idle)s. Cancel to stop before the next write.")
                            }
                        }.font(.callout)
                    }
                }
            }
        } else if let plan = model.plan, model.result == nil, model.favouriteResult == nil {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(plan.albumExists ? "Use existing album" : "Create album on first addition")
                    Spacer()
                    reviewActions
                }
                VStack(alignment: .leading) {
                    Text(plan.albumExists ? "Use existing album" : "Create album on first addition")
                    reviewActions
                }
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack { settings }
                VStack(alignment: .leading) { settings }
            }
        }
    }

    private var reviewActions: some View {
        HStack {
            Picker("Scope", selection: $firstFive) {
                Text("First 5").tag(true)
                Text("All ready").tag(false)
            }.fixedSize()
            Spacer(minLength: 8)
            Button("Review & Add \(count)…") { confirming = true }
                .buttonStyle(.borderedProminent).disabled(count == 0).fixedSize()
        }
    }

    private func planView(_ plan: SyncPlan) -> some View {
        VStack(alignment: .leading) {
            Picker("Review", selection: $showIssues) {
                Text("Planned additions (\(count))").tag(false)
                Text("Issues (\(plan.issues.count))").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if showIssues {
                LazyVStack(alignment: .leading) {
                    ForEach(plan.issues.indices, id: \.self) { Text(plan.issues[$0]).textSelection(.enabled) }
                }
            } else {
                LazyVStack(alignment: .leading) {
                    ForEach(0..<count, id: \.self) { i in
                        let item = plan.ready[i]
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.label).textSelection(.enabled)
                            if item.favourite == true { Label("Favourite", systemImage: "heart.fill") }
                            Text("\(item.kind) • \(item.date?.formatted() ?? "No known date")")
                                .font(.callout).foregroundStyle(.secondary)
                        }.padding(.vertical, 3).accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}
