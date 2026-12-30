import SwiftUI

// Select the property wrapper, not the newer Xcode-only macro overload.
typealias ViewState<T> = SwiftUI.State<T>

@main
struct Extractor: App {
    var body: some Scene {
        Window("iPhone Photo Extractor", id: "main") {
            RecoveryView().padding(28).frame(minWidth: 740, minHeight: 550)
        }
        .defaultSize(width: 800, height: 620)
    }
}

struct RecoveryView: View {
    @ViewState private var folder: URL?
    @ViewState private var password = ""
    @ViewState private var opened: (Backup, Summary)?
    @ViewState private var result: SampleResult?
    @ViewState private var busy = ""
    @ViewState private var errorMessage = ""
    @ViewState private var browsing = false
    @ViewState private var syncing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("iPhone Photo Extractor", systemImage: "photo.on.rectangle.angled").font(.largeTitle)
            Text("Read-only backup  /  Folder sample or optional System Photo Library sync").foregroundStyle(.secondary)
            Divider()
            if let (backup, summary) = opened {
                HStack {
                    Text("Recovery summary").font(.title2.bold())
                    Spacer()
                    Button("Close Backup") { opened = nil; folder = nil; result = nil; errorMessage = "" }
                }
                Text("\(backup.device)  •  \(backup.date?.formatted() ?? "Date unavailable")")
                Text(summary.text).lineSpacing(5)
                Text("Manifest estimates only, not verified contents. Pairs and renders are inferred from filenames. Only supported DCIM paths are counted.").foregroundStyle(.secondary)
                if summary.sample.isEmpty {
                    Text("No sample-eligible originals. Sync can check larger files.").foregroundStyle(.orange)
                }
                HStack {
                    Button("Browse Photos") { browsing = true }.disabled(summary.items.isEmpty)
                    Button("Export Sample (\(summary.sample.count) items)") { export(backup, summary) }
                        .buttonStyle(.borderedProminent).disabled(summary.sample.isEmpty)
                    Button("Sync to Photos…") { syncing = true }.disabled(summary.items.isEmpty)
                }
                .sheet(isPresented: $browsing) { Browser(backup: backup, items: summary.items) }
                .sheet(isPresented: $syncing) { SyncView(backup: backup, items: summary.items) }
                if let result {
                    HStack {
                        Text("\(result.verified) files verified • \(result.failed) failed. See Report.txt.")
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result.url]) }
                    }
                    if result.failed > 0 { Text("Incomplete sample. Check failures before importing.").foregroundStyle(.red) }
                    Text("Check resolution, playback and edits first. Quit Photos. Hold Option while opening Photos, choose Create New, then File > Import. Select Originals together, then Edits separately. Check Live Photo pairing. Do not set this as the System Photo Library.")
                }
            } else {
                Text("Open a copied encrypted Finder backup").font(.title2.bold())
                Text("Select the local folder containing Manifest.plist and Manifest.db (up to 512 MiB). Keep the copy and exported files outside cloud-synced folders.")
                HStack {
                    Button("Choose Backup…") {
                        if let choice = choose("Select copied backup") {
                            folder = choice; errorMessage = ""; password = ""
                        }
                    }
                    Text(folder?.lastPathComponent ?? "No folder selected").lineLimit(1)
                }
                SecureField("Known backup password", text: $password).textFieldStyle(.roundedBorder)
                Button("Open Backup", action: unlock).keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty || folder == nil)
            }
            if !busy.isEmpty { ProgressView(busy).controlSize(.small) }
            if !errorMessage.isEmpty { Text(errorMessage).foregroundStyle(.red) }
            Spacer()
        }.disabled(!busy.isEmpty)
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
            } catch { errorMessage = (error as? Problem ?? .format).rawValue }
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
            } catch {
                errorMessage = (error as? Problem ?? .write).rawValue + " Discard any partial sample."
            }
        }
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
                Text("Browse Photos").font(.title2)
                Spacer()
                Button("Done") { dismiss() }
            }
            HStack {
                List(items, selection: $selected) { item in
                    VStack(alignment: .leading) {
                        Text(item.id)
                        Text("\(item.kind)  \(item.editStatus)").foregroundStyle(.secondary)
                    }
                }
                VStack {
                    if let preview {
                        Image(decorative: preview, scale: 1).resizable().scaledToFit()
                    }
                    Text(status)
                    if let item = items.first(where: { $0.id == selected }) {
                        Text(item.files.map { $0.name + ($0.eligible ? "" : " (unsupported)") }.joined(separator: "\n"))
                    } else { Text("Select an item for a still preview.") }
                }.frame(width: 310)
            }
        }.padding().frame(width: 780, height: 500)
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
