import SwiftUI
import Network

struct MetadataTorrentView: View {
    let id: UUID
    @EnvironmentObject private var catalog: CatalogStore
    @State private var suggested = Set<String>()
    @State private var queuePosition = ""
    @State private var fileBytes: Int64 = 0
    @StateObject private var route = Route()
    @State private var picker = false
    @State private var cellular = false
    @State private var manifest: Data?
    @State private var parts = [MetadataPart]()
    @State private var selected = Set<String>()
    @State private var needs: MetadataNeeds?
    @State private var free: Int64?
    @State private var worker: Task<Void, Never>?
    @State private var status = ""
    @State private var swarm = ""
    @State private var progress: Double?
    @State private var active: String?

    private var available: [MetadataPart] { parts.filter { needs?.needs($0) == true } }
    private var queue: [MetadataPart] { available.filter { selected.contains($0.id) } }
    private var largest: Int64 { queue.map { $0.file.size }.max() ?? 0 }
    private var estimate: String { Storage.label(queue.reduce(0) { $0 + $1.bytes }) }

    var body: some View {
        List {
            Section {
                Button("Open metadata .torrent") { picker = true }.disabled(worker != nil)
                if !status.isEmpty { Text(status).textSelection(.enabled) }
                if !swarm.isEmpty { Text(swarm).font(.footnote).textSelection(.enabled) }
                if worker != nil {
                    if !queuePosition.isEmpty { Text(queuePosition).font(.subheadline) }
                    if let progress { DownloadMeter(value: progress, size: fileBytes) }
                    else { ProgressView() }
                    Button("Stop") { worker?.cancel() }
                }
            }
            if manifest != nil {
                Section("Selected files") {
                    LabeledContent("Estimated transfer", value: estimate)
                    LabeledContent("Largest temporary file", value: Storage.label(largest))
                    if let free { LabeledContent("Available", value: Storage.label(free)) }
                    Text("Includes shared pieces. Retries use extra data. Allow 64 MiB spare plus space for new titles. Each file is removed after import.")
                        .font(.caption)
                    if !queue.isEmpty && (free ?? 0) - largest < 64 * 1024 * 1024 {
                        Text("Insufficient storage. Choose smaller files or free up space.").foregroundStyle(.red)
                        Button("Check again") { free = try? Storage.available() }
                    }
                    Button("Download selected (\(queue.count))") {
                        if route.cellular { cellular = true }
                        else { run(allowCellular: false) }
                    }
                    .disabled(worker != nil || queue.isEmpty || route.current?.status != .satisfied ||
                              (free ?? 0) - largest < 64 * 1024 * 1024)
                    Text("Keep this screen open. Trackers and peers see your IP. Stopping saves completed imports. The current file starts over next time.")
                        .font(.caption)
                }
                Section("Possible matches") {
                    Text("Only files for missing record types are shown. Exact matches are known after reading each compressed file. Files are processed smallest first.")
                        .font(.caption)
                    if !suggested.isEmpty {
                        Text("Suggestions use indexed filenames and catalog sources. Tap any file to change your selection.")
                            .font(.caption)
                        Button("Clear selection") { selected.removeAll() }
                            .disabled(worker != nil || selected.isEmpty)
                        Button("Restore suggestions") { selected = suggested }
                            .disabled(worker != nil)
                    }
                    ForEach(available) { part in
                        Button {
                            if !selected.insert(part.id).inserted { selected.remove(part.id) }
                        } label: {
                            HStack {
                                Image(systemName: selected.contains(part.id) ? "checkmark.circle.fill" : "circle")
                                VStack(alignment: .leading) {
                                    if suggested.contains(part.id) {
                                        Text("Suggested").font(.caption.bold())
                                    }
                                    Text(part.file.path).foregroundStyle(.primary)
                                    Text(part.kind.rawValue).font(.caption)
                                    Text("\(Storage.label(part.file.size)) file • \(Storage.label(part.bytes)) transfer")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(worker != nil)
                    }
                }
            }
        }
        .navigationTitle("Metadata torrent")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $picker) {
            ManifestPicker(metadata: true) { url in
                picker = false
                if let url { inspect(url) }
            }
        }
        .alert("Allow cellular for this queue?", isPresented: $cellular) {
            Button("Allow once") { run(allowCellular: true) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Estimated transfer \(estimate) plus any retries.") }
        .onDisappear { worker?.cancel() }
    }

    private func inspect(_ url: URL) {
        let catalog = id
        swarm = ""
        status = "Checking torrent and indexed filenames…"
        selected.removeAll()
        manifest = nil
        parts = []
        swarm = ""
        worker = Task {
            defer { worker = nil }
            do {
                let result = try await Task.detached {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let limit = 64 * 1024 * 1024
                    guard let bytes = try handle.read(upToCount: limit + 1), bytes.count <= limit else {
                        throw IndexError("Choose a nonempty .torrent descriptor up to 64 MiB.")
                    }
                    let torrent = try TorrentMetainfo(data: bytes)
                    return (bytes, MetadataPart.list(torrent, catalog: catalog), torrent.files.count)
                }.value
                try Task.checkCancellation()
                let check = try await FileIndex.shared.metadataNeeds(catalog)
                guard check.sources > 0 else { throw IndexError("Index your book torrents first in Files.") }
                free = try Storage.available()
                let missing = try await FileIndex.shared.missingTitleSources(catalog)
                let books = self.catalog.books
                let families = Set(missing.compactMap { i -> MetadataFamily? in
                    guard books.indices.contains(i), books[i].metadataSource != true else { return nil }
                    let book = books[i]
                    return MetadataFamily.identify(book.title) ??
                        MetadataFamily.identify(book.fileName ?? "") ??
                        MetadataFamily.identify(book.collection ?? "")
                })
                suggested = check.suggestions(result.1, families: families)
                selected = suggested
                needs = check
                manifest = result.0
                parts = result.1
                let done = parts.filter { check.completed.contains($0.id) }.count
                status = "\(available.count) candidates out of \(result.2) files. \(done) already processed."
                if available.isEmpty {
                    status += " No remaining supported files for missing MD5 or Z-Library 3 records."
                }
            } catch { status = error.localizedDescription }
        }
    }

    private func run(allowCellular: Bool) {
        guard let manifest, worker == nil else { return }
        let pending = queue
        swarm = ""
        worker = Task {
            defer {
                worker = nil
                queuePosition = ""
                active = nil
                progress = nil
                free = try? Storage.available()
            }
            do {
                try Storage.require(largest, free: Storage.available())
                needs = try await FileIndex.shared.metadataNeeds(id)
                var summary = ""
                var finished = 0
                for (index, part) in pending.enumerated() {
                    try Task.checkCancellation()
                    guard needs?.needs(part) == true else { continue }
                    queuePosition = "File \(index + 1) of \(pending.count)"
                    fileBytes = part.file.size
                    summary = try await process(part, data: manifest, allowCellular: allowCellular)
                    finished += 1
                    selected.remove(part.id)
                    free = try Storage.available()
                    needs = try await FileIndex.shared.metadataNeeds(id)
                    suggested.formIntersection(available.map(\.id))
                }
                status = "Imported \(finished) files. Skipped \(pending.count - finished) no longer needed. \(summary)"
            } catch {
                if Task.isCancelled { swarm = "" }
                status = Task.isCancelled ? "Stopped. Completed imports saved." : error.localizedDescription
            }
        }
    }

    private func process(_ part: MetadataPart, data: Data, allowCellular: Bool) async throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            active = nil
            try? FileManager.default.removeItem(at: url)
        }
        swarm = ""
        active = part.id
        status = "Downloading \(part.file.name)…"
        progress = 0
        try await TorrentTransferEngine().download(item: part.file, destination: url,
            cellular: allowCellular, supplied: data, status: { swarm = $0 }) { value in
            Task { @MainActor in if active == part.id && progress != nil { progress = value } }
        }
        try Task.checkCancellation()
        progress = nil
        status = "Matching \(part.file.name)…"
        return try await FileIndex.shared.importTitles(id, url: url, part: part.id) { rows in
            Task { @MainActor in if active == part.id { status = "\(part.file.name) • \(rows) rows read" } }
        }
    }
}
