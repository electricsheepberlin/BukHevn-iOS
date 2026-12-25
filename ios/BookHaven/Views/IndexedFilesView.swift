import SwiftUI
import Network

final class Route: ObservableObject {
    @Published var current: NWPath?
    private let monitor = NWPathMonitor()
    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.current = path }
        }
        monitor.start(queue: DispatchQueue(label: "IndexRoute"))
    }
    deinit { monitor.cancel() }
    var cellular: Bool { current?.usesInterfaceType(.cellular) == true }
}

struct IndexedFilesView: View {
    let id: UUID
    let sources: [Book]
    @EnvironmentObject private var downloads: DownloadQueueStore
    @StateObject private var route = Route()
    @State private var counts = [Int:Int]()
    @State private var worker: Task<Void,Never>?
    @State private var runID = UUID()
    @State private var consent = false
    @State private var allowed = false
    @State private var status = ""
    @State private var swarm = ""
    @State private var free: Int64?
    @State private var failures = [String]()
    @State private var query = ""
    @State private var page = 0
    @State private var results = [FileSelection]()
    @State private var ready = false

    private var pending: [Int] {
        sources.indices.filter { counts[$0] == nil && (sources[$0].torrentURL != nil || sources[$0].manifestURL != nil) }
    }

    private var estimate: String {
        let rows = pending.map { sources[$0] }
        guard rows.allSatisfy({ ($0.manifestBytes ?? 0) > 0 && ($0.fileCount ?? 0) > 0 }) else {
            return "Unknown · checked per torrent"
        }
        return Storage.label(rows.reduce(Int64(0)) {
            $0 + Storage.estimate(bytes: $1.manifestBytes ?? 0, files: $1.fileCount ?? 0)
        })
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Metadata only") {
                    Text("\(counts.count) indexed · \(pending.count) pending · \(counts.values.reduce(0,+)) files")
                    LabeledContent("Available", value: free.map(Storage.label) ?? "Checking…")
                    LabeledContent("Estimated extra storage", value: estimate)
                    Text("Keeps 64 MiB spare. Magnets may expose your IP to trackers and peers. Keep the app open.")
                        .font(.caption)
                    if let worker {
                        ProgressView(status)
                        if !swarm.isEmpty { Text(swarm).font(.footnote) }
                        Button("Pause indexing") { worker.cancel() }
                    } else {
                        Button(counts.isEmpty ? "Index filenames" : "Index remaining torrents") {
                            if route.cellular { consent = true } else { start(false) }
                        }
                        .disabled(!ready || pending.isEmpty || route.current?.status != .satisfied)
                        if route.current?.status != .satisfied { Text("Waiting for network…") }
                        if !status.isEmpty { Text(status) }
                    }
                    Button("Check storage") { free = try? Storage.available() }
                    if !failures.isEmpty {
                        DisclosureGroup("\(failures.count) failed") {
                            ForEach(failures.indices, id: \.self) { Text(failures[$0]).font(.caption) }
                        }
                    }
                }
                Section("Indexed files · page \(page + 1)") {
                    ForEach(results.prefix(100), id: \.self) { item in
                        VStack(alignment: .leading) {
                            Text(item.displayTitle).font(.headline)
                            if let citation = item.citation { Text(citation.summary).font(.caption) }
                            Text(sources[item.source].title).font(.caption)
                            Button("Download \(Storage.label(item.size))") { downloads.enqueue(item) }
                                .disabled(item.size == 0 || downloads.jobs.contains { $0.bookID == item.id })
                        }
                    }
                    if page > 0 { Button("Previous page") { page -= 1 } }
                    if results.count > 100 { Button("Next page") { page += 1 } }
                    if results.isEmpty { Text("No indexed matches yet.") }
                }
            }
            .navigationTitle("Files")
            .searchable(text: $query, prompt: "Title, author or path")
            .onChange(of: query) { _, _ in page = 0 }
            .task {
                do {
                    free = try Storage.available()
                    counts = try await FileIndex.shared.counts(id)
                    ready = true
                } catch { status = error.localizedDescription }
            }
            .task(id: "\(counts.count)/\(page)/\(query)") {
                do {
                    try await Task.sleep(for: .milliseconds(200))
                    let matches = try await FileIndex.shared.search(id, query: query, page: page)
                    try Task.checkCancellation()
                    results = matches.filter { sources.indices.contains($0.source) }
                } catch { if !Task.isCancelled { status = error.localizedDescription } }
            }
            .onChange(of: route.cellular) { _, cell in
                if cell && !allowed && worker != nil {
                    worker?.cancel()
                    consent = true
                }
            }
            .alert("Use cellular data for metadata?", isPresented: $consent) {
                Button("Allow for this run") { start(true) }
                Button("Wait for Wi-Fi", role: .cancel) {}
            } message: {
                Text("This may transfer large amounts of data. Carrier charges may apply.")
            }
            .onDisappear { worker?.cancel() }
        }
    }

    private func start(_ cellular: Bool) {
        let previous = worker
        let token = UUID()
        runID = token
        allowed = cellular
        swarm = ""
        worker = Task {
            await previous?.value
            failures.removeAll()
            defer { if runID == token { worker = nil } }
            for i in pending {
                if Task.isCancelled { break }
                let book = sources[i]
                swarm = ""
                status = "Reading \(book.title)"
                do {
                    let space = try Storage.available()
                    free = space
                    let needed = Storage.estimate(bytes: book.manifestBytes ?? 0, files: book.fileCount ?? 0)
                    try Storage.require(needed, free: space)
                    let data = try await TorrentTransferEngine.metadata(book, cellular: cellular) { swarm = $0 }
                    try Task.checkCancellation()
                    swarm = ""
                    status = "Indexing \(book.title)"
                    let count = try await FileIndex.shared.add(id, source: i, data: data, expected: book.infoHash)
                    counts[i] = count
                    free = try Storage.available()
                } catch {
                    if Task.isCancelled { break }
                    failures.append("\(book.title) — \(error.localizedDescription)")
                    if error is IndexError && error.localizedDescription.hasPrefix("Need ") { break }
                }
            }
            if Task.isCancelled {
                status = "Paused. Completed torrents are saved."

            } else {
                status = failures.isEmpty ? "Finished indexing." : "Incomplete. Check the errors and retry."
            }
        }
    }
}
