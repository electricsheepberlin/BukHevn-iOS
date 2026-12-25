import SwiftUI
import Network

struct MetadataView: View {
    let id: UUID
    @StateObject private var route = Route()
    @State private var files = [FileSelection]()
    @State private var picked: FileSelection?
    @State private var picker = false
    @State private var inventory = false
    @State private var candidates = [Book]()
    @State private var preview = [FileSelection]()
    @State private var manifest: Data?
    @State private var askCellular = false
    @State private var pending: Book?
    @State private var worker: Task<Void, Never>?
    @State private var status = ""
    @State private var swarm = ""
    @State private var free: Int64?
    @State private var progress: Double?
    @State private var fileBytes: Int64?

    var body: some View {
        List {
            Section("1. Index book files first") {
                Text("Only records matching files already in this index are retained. Import again after indexing more files. Unmatched entries keep their filenames.")
                if let free { LabeledContent("Available", value: Storage.label(free)) }
                if worker != nil {
                    if let progress { DownloadMeter(value: progress, size: fileBytes) }
                    else { ProgressView() }
                    Button("Cancel") { worker?.cancel() }
                }
                if !status.isEmpty { Text(status).textSelection(.enabled) }
                if !swarm.isEmpty { Text(swarm).font(.footnote).textSelection(.enabled) }
            }
            Section("2. Add book records") {
                NavigationLink("Choose files from a .torrent") { MetadataTorrentView(id: id) }
                    .disabled(worker != nil)
                Button("Import metadata from Files") { inventory = false; picker = true }
                    .disabled(worker != nil)
                Text("Choose JSON Lines, a small JSON array, or CSV with MD5 and title. Gzip is supported. For Z-Library 3, import both the records and file map.")
                    .font(.caption)
            }
            Section("Find records in a separate inventory") {
                Button("Open metadata inventory JSON") { inventory = true; picker = true }
                    .disabled(worker != nil)
                Text("This keeps your existing file index. Choose a source to inspect its metadata files.")
                    .font(.caption)
                ForEach(candidates, id: \.self) { book in
                    Button(book.title) {
                        if route.cellular { pending = book; askCellular = true }
                        else { inspect(book, cellular: false) }
                    }
                    .disabled(worker != nil || route.current?.status != .satisfied)
                }
            }
            Section("Downloadable metadata") {
                Text("Downloads the selected metadata file and imports it. Trackers and peers can see your IP. Keep this screen open.")
                    .font(.caption)
                if files.isEmpty && preview.isEmpty {
                    Text("No supported metadata files found. Include metadata torrents in your inventory and index them in Files, or use a local export above.")
                }
                ForEach(preview + files, id: \.self) { item in
                    Button {
                        picked = item
                    } label: {
                        VStack(alignment: .leading) {
                            Text(item.name)
                            Text(Storage.label(item.size)).font(.caption)
                        }
                    }
                    .disabled(worker != nil || route.current?.status != .satisfied)
                }
            }
        }
        .navigationTitle("Book metadata")
        .task {
            do {
                free = try Storage.available()
                files = try await FileIndex.shared.shards(id)
            } catch { status = error.localizedDescription }
        }
        .sheet(isPresented: $picker) {
            ManifestPicker(metadata: true) { url in
                picker = false
                if let url {
                    if inventory { loadInventory(url) }
                    else { run(local: url) }
                }
            }
        }
        .alert("Inspect metadata over cellular?", isPresented: $askCellular) {
            Button("Allow once") { if let pending { inspect(pending, cellular: true) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert(item: $picked) { file in
            let cell = route.cellular
            return Alert(title: Text(cell ? "Allow cellular data for this download?" : "Download and import?"),
                         message: Text("\(file.name) · \(Storage.label(file.size)) plus database space"),
                         primaryButton: .default(Text(cell ? "Allow once" : "Download")) {
                             run(remote: file, cellular: cell)
                         }, secondaryButton: .cancel())
        }
        .onDisappear { worker?.cancel() }
    }

    private func loadInventory(_ url: URL) {
        swarm = ""
        worker = Task {
            defer { worker = nil }
            status = "Checking inventory…"
            preview = []
            manifest = nil
            candidates = []
            do {
                candidates = try await Task.detached {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let books = try TorrentCatalogRepository().loadBooks(from: Data(contentsOf: url))
                    return books.filter { $0.metadataSource == true }.sorted {
                        $0.title.hasPrefix("aa_derived_mirror_metadata_") && !$1.title.hasPrefix("aa_derived_mirror_metadata_")
                    }
                }.value
                status = "\(candidates.count) metadata sources found. Inspect one to list its files."
            } catch { status = error.localizedDescription }
        }
    }

    private func inspect(_ book: Book, cellular: Bool) {
        swarm = ""
        worker = Task {
            defer { worker = nil }
            preview = []
            manifest = nil
            status = "Inspecting \(book.title)…"
            do {
                let bytes = try await TorrentTransferEngine.metadata(book, cellular: cellular) { swarm = $0 }
                let catalog = id
                preview = try await Task.detached {
                    let torrent = try TorrentMetainfo(data: bytes)
                    let hash = torrent.hex
                    return torrent.files.enumerated().compactMap { i, file -> FileSelection? in
                        guard let name = file.path.last,
                              name.range(of: Bibliography.shard, options: .regularExpression) != nil else { return nil }
                        return FileSelection(catalog: catalog, source: -1, position: i,
                                             path: file.path.joined(separator: "/"), size: file.length, hash: hash)
                    }
                }.value
                manifest = bytes
                status = "\(preview.count) supported files found. See Downloadable metadata."
            } catch { status = error.localizedDescription }
        }
    }

    private func run(local: URL? = nil, remote: FileSelection? = nil, cellular: Bool = false) {
        guard worker == nil else { return }
        swarm = ""
        worker = Task {
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                if remote != nil { try? FileManager.default.removeItem(at: temporary) }
                free = try? Storage.available()
                worker = nil
                progress = nil
            }
            do {
                if let remote {
                    fileBytes = remote.size
                    progress = 0
                    status = "Downloading \(remote.name)…"
                    try await TorrentTransferEngine().download(item: remote, destination: temporary, cellular: cellular, supplied: remote.source == -1 ? manifest : nil, status: { swarm = $0 }) { value in
                        Task { @MainActor in progress = value }
                    }
                }
                try Task.checkCancellation()
                progress = nil
                status = "Matching against indexed filenames…"
                let summary = try await FileIndex.shared.importTitles(id, url: local ?? temporary) { rows in
                    Task { @MainActor in status = "Read \(rows) records…" }
                }
                status = summary
            } catch {
                if Task.isCancelled { swarm = "" }
                status = Task.isCancelled ? "Cancelled." : error.localizedDescription
            }
        }
    }
}
