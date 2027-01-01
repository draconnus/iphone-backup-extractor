import SwiftUI

// Select the property wrapper, not the newer Xcode-only macro overload.
typealias ViewState<T> = SwiftUI.State<T>

@main
struct Extractor: App {
    var body: some Scene {
        Window("iPhone Backup Extractor", id: "main") {
            RecoveryView().frame(minWidth: 700, minHeight: 500)
        }
        .defaultSize(width: 820, height: 650)
        .windowToolbarStyle(.unified)
    }
}

struct RecoveryView: View {
    @ViewState private var folder: URL?
    @ViewState private var password = ""
    @ViewState private var opened: (Backup, Summary)?
    @ViewState private var result: SampleResult?
    @ViewState private var reviewingSample = false
    @ViewState private var busy = ""
    @ViewState private var errorMessage = ""
    @ViewState private var browsing = false
    @ViewState private var syncing = false
    @ViewState private var hiding = false
    @FocusState private var enteringPassword: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let (backup, summary) = opened {
                ScrollView {
                    BackupOverview(device: backup.device, date: backup.date, summary: summary,
                                   browse: { browsing = true }, export: { export(backup, summary) },
                                   sync: { syncing = true }, hide: { hiding = true })
                        .disabled(!busy.isEmpty)
                }
                .sheet(isPresented: $browsing) { Browser(backup: backup, items: summary.items) }
                .sheet(isPresented: $syncing) { SyncView(backup: backup, items: summary.items) }
                .sheet(isPresented: $hiding) {
                    HiddenSheet(backup: backup) {
                        let parent = try FileManager.default.url(for: .applicationSupportDirectory,
                            in: .userDomainMask, appropriateFor: nil, create: false)
                        return HiddenSession(ledger: try Ledger(parent: parent, outside: backup.root),
                                             store: SystemPhotos(), stage: backup.stage, version: backup.sourceVersion)
                    }
                }
            } else {
                ScrollView {
                    welcome.padding(.vertical, 20)
                        .containerRelativeFrame(.vertical, alignment: .center) { length, _ in max(length, 450) }
                }.disabled(!busy.isEmpty)
            }
            if !busy.isEmpty {
                ProgressView(busy).controlSize(.small).padding()
            } else if !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red).padding()
            }
        }
        .toolbar {
            if result != nil {
                Button("Review Sample", systemImage: "doc.text") { reviewingSample = true }
                    .help("Review Sample")
            }
            if opened != nil {
                Button("Close Backup", systemImage: "eject", action: closeBackup)
                    .labelStyle(.titleAndIcon).help("Close Backup").disabled(!busy.isEmpty)
            }
        }
        .sheet(isPresented: $reviewingSample) {
            if let result { SampleReview(result: result) }
        }
    }

    private var welcome: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 112, height: 112)
                .accessibilityHidden(true)
            Text(folder == nil ? "Open a Backup" : "Unlock Backup")
                .font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            if let folder {
                Label(folder.lastPathComponent, systemImage: "folder.fill")
                    .lineLimit(1).truncationMode(.middle).help(folder.lastPathComponent)
                SecureField("Backup password", text: $password)
                    .textFieldStyle(.roundedBorder).focused($enteringPassword)
                    .accessibilityLabel("Backup password")
                HStack {
                    Button("Choose Another…", action: chooseBackup).keyboardShortcut("o")
                    Button("Open Backup", action: unlock).keyboardShortcut(.defaultAction)
                        .disabled(password.isEmpty)
                }
            } else {
                Text("Recover photos and videos from a copy of an encrypted Finder backup. You’ll need its password.")
                Button("Choose Backup…", action: chooseBackup)
                    .keyboardShortcut("o").buttonStyle(.borderedProminent)
                Text("Choose the folder containing Manifest.plist and Manifest.db (up to 512 MiB).")
                    .foregroundStyle(.secondary)
            }
            Label("The backup is read-only. Keep the copy and exports outside cloud-synced folders.", systemImage: "lock")
                .font(.callout).foregroundStyle(.secondary)
        }
        .controlSize(.large).multilineTextAlignment(.center)
        .frame(width: 380).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chooseBackup() {
        guard let choice = choose("Select copied backup") else { return }
        folder = choice
        errorMessage = ""
        password = ""
        enteringPassword = true
    }

    private func closeBackup() {
        opened = nil
        folder = nil
        result = nil
        errorMessage = ""
    }

    private func choose(_ prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.prompt = prompt
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func unlock() {
        guard let folder else { return }
        let entry = password
        password = ""
        busy = "Opening manifest and counting media…"
        errorMessage = ""
        Task {
            defer { busy = "" }
            do {
                opened = try await Task.detached {
                    let backup = try Backup(folder: folder, password: entry)
                    return (backup, Summary(backup.inventory))
                }.value
            } catch {
                errorMessage = (error as? Problem ?? .format).rawValue
                enteringPassword = true
            }
        }
    }

    private func export(_ backup: Backup, _ summary: Summary) {
        guard let destination = choose("Save private sample here") else { return }
        busy = "Writing and checking sample…"
        errorMessage = ""
        result = nil
        Task {
            defer { busy = "" }
            do {
                result = try await Task.detached { try backup.export(summary, to: destination) }.value
                reviewingSample = true
            } catch {
                errorMessage = (error as? Problem ?? .write).rawValue + " Discard any partial sample."
            }
        }
    }
}

struct BackupOverview: View {
    let device: String
    let date: Date?
    let summary: Summary
    let browse, export, sync, hide: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: "iphone").font(.largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(device).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text(date.map { "Backed up \($0.formatted(date: .long, time: .shortened))" } ?? "Backup date unavailable")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Label("Read-only", systemImage: "lock").foregroundStyle(.secondary).fixedSize()
            }
            Divider()
            HStack {
                Text("Photos").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Browse Photos", systemImage: "rectangle.grid.2x2", action: browse)
                    .disabled(summary.items.isEmpty).keyboardShortcut("b")
            }
            GroupBox {
                VStack(spacing: 14) {
                    HStack {
                        metric("Stills", "photo", "Still")
                        Divider()
                        metric("Videos", "video", "Video")
                        Divider()
                        metric("Live candidates", "livephoto", "Live candidate")
                    }.fixedSize(horizontal: false, vertical: true)
                    Divider()
                    HStack {
                        Text("\(summary.fileCount) media files, including \(summary.renders) rendered edits")
                        Spacer()
                        Text("Estimated: \(summary.estimated)").fontWeight(.medium)
                    }
                }.padding(10)
            }
            VStack(alignment: .leading, spacing: 9) {
                Text("Recovery summary").font(.headline).accessibilityAddTraits(.isHeader)
                Grid(horizontalSpacing: 28, verticalSpacing: 8) {
                    GridRow {
                        detail("Missing renders", summary.missing.count)
                        detail("Groups without originals", summary.counts["Original not listed", default: 0])
                    }
                    GridRow {
                        detail("Unrecognized entries", summary.skipped)
                        detail("Unsupported for sample", summary.unsupported)
                    }
                }
                Text("Only supported DCIM paths are counted. Size is estimated from known records. Files aren’t verified. Pairing and edits are inferred from filenames. Samples require readable records and files under 512 MiB.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            GroupBox {
                VStack(spacing: 12) {
                    HStack {
                        Label(sampleHint, systemImage: "folder")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Export Sample…", action: export).buttonStyle(.borderedProminent)
                            .disabled(summary.sample.isEmpty).fixedSize()
                    }
                    Divider()
                    HStack {
                        Label("Review additions to the System Photo Library.", systemImage: "photo.on.rectangle")
                        Spacer()
                        Button("Sync to Photos…", action: sync)
                            .disabled(summary.items.isEmpty && summary.skipped == 0).fixedSize()
                    }
                    Divider()
                    HStack {
                        Label("Check hidden status for previous imports.", systemImage: "eye.slash")
                        Spacer()
                        Button("Sync Hidden Items…", action: hide).fixedSize()
                    }
                }.padding(10)
            }
        }.padding(32).frame(maxWidth: 900)
    }

    private var sampleHint: String {
        let count = summary.sample.count
        if count == 0 { return "No eligible originals. Sync can check larger files." }
        return "Check a sample first (\(count) \(count == 1 ? "item" : "items")). Files are unencrypted."
    }

    private func metric(_ title: String, _ symbol: String, _ kind: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
            Text(summary.counts[kind, default: 0].formatted()).font(.title.bold()).monospacedDigit()
            Text(title).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }

    private func detail(_ title: String, _ count: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(count.formatted()).monospacedDigit().fontWeight(.medium)
        }.accessibilityElement(children: .combine)
    }
}

struct SampleReview: View {
    let result: SampleResult
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(result.failed > 0 ? "Incomplete Sample" : "Sample Exported",
                  systemImage: result.failed > 0 ? "exclamationmark.triangle" : "checkmark.circle")
                .font(.title.bold()).accessibilityAddTraits(.isHeader)
            Text("\(result.verified) files verified • \(result.failed) failed. Review Report.txt before importing.")
            Text("Check resolution, playback, edits and Live Photo pairing.")
            GroupBox("Import into a separate library") {
                Text("Quit Photos. Hold Option while opening Photos, choose Create New, then File > Import. Select Originals together, then Edits separately. Do not set this as the System Photo Library.")
                    .fixedSize(horizontal: false, vertical: true).padding(6)
            }
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result.url]) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 500)
    }
}

struct Browser: View {
    let backup: Backup
    let items: [Item]
    @Environment(\.dismiss) var dismiss
    @ViewState private var selected: String?
    @ViewState private var preview: CGImage?
    @ViewState private var status = ""

    var body: some View {
        VStack {
            HStack {
                Text("Browse Photos").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(backup.device).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HSplitView {
                List(items, selection: $selected) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.id).lineLimit(1).truncationMode(.middle).help(item.id)
                        Text([item.kind, item.editStatus].filter { !$0.isEmpty }.joined(separator: " • "))
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).accessibilityElement(children: .combine)
                }.frame(minWidth: 260).accessibilityLabel("Backup items")
                VStack {
                    if let preview {
                        Image(preview, scale: 1, label: Text("Original still preview")).resizable().scaledToFit()
                    }
                    if status == "Loading preview…" { ProgressView(status) }
                    else if !status.isEmpty { Text(status) }
                    if let item = items.first(where: { $0.id == selected }) {
                        ScrollView {
                            Text(item.files.map { $0.name + ($0.eligible ? "" : " (unsupported)") }.joined(separator: "\n"))
                                .textSelection(.enabled)
                        }.frame(maxHeight: 100)
                    } else {
                        ContentUnavailableView("Select an Item", systemImage: "photo",
                                               description: Text("Choose a still to preview it here."))
                    }
                }.padding().frame(minWidth: 290, maxWidth: .infinity, maxHeight: .infinity)
            }
        }.padding().frame(minWidth: 650, idealWidth: 760, minHeight: 400, idealHeight: 500)
        .task(id: selected) {
            preview = nil
            status = ""
            guard let item = items.first(where: { $0.id == selected }) else { return }
            guard let file = item.originals.first(where: { !$0.video }) else {
                status = "No original still preview. Check videos in the sample."
                return
            }
            status = "Loading preview…"
            do {
                let image = try await Task.detached { [backup] in try backup.thumbnail(file) }.value
                guard !Task.isCancelled else { return }
                preview = image
                status = ""
            } catch {
                if !Task.isCancelled { status = "Preview unavailable. " + (error as? Problem ?? .file).rawValue }
            }
        }
    }
}
