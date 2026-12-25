import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            LibraryView()
                .tag(0)
                .tabItem { Label("Library", systemImage: "books.vertical") }

            SearchView()
                .id(catalog.indexID)
                .tag(1)
                .tabItem { Label("Search", systemImage: "magnifyingglass") }

            Group {
                if let id = catalog.indexID {
                    IndexedFilesView(id: id, sources: catalog.books).id(id)
                } else {
                    ContentUnavailableView("Import a JSON inventory in Settings", systemImage: "doc")
                }
            }
            .tag(3)
            .tabItem { Label("Files", systemImage: "folder") }

            SettingsView()
                .tag(2)
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            tab = 2
            catalog.importManifest(from: url)
        }
    }
}

private struct LibraryView: View {
    @EnvironmentObject private var catalog: CatalogStore

    var body: some View {
        NavigationStack {
            Group {
                if catalog.savedFiles.isEmpty && catalog.savedBooks.isEmpty {
                    ContentUnavailableView(
                        "No saved books",
                        systemImage: "books.vertical",
                        description: Text("Use the bookmark button on a book to save it here.")
                    )
                } else {
                    List {
                        ForEach(catalog.savedFiles) { FileLink(item: $0) }
                        ForEach(catalog.savedBooks) { book in
                            NavigationLink(value: book) {
                                BookRow(book: book, isSaved: true)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Library")
            .navigationDestination(for: Book.self) { book in
                BookDetailView(book: book)
            }
        }
    }
}

private struct SearchView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @State private var query = ""
    @State private var collection: String?
    @State private var page = 0
    @State private var files = [FileSelection]()
    @State private var loading = true
    @State private var failure: String?

    private struct Request: Equatable {
        let query: String
        let collection: String?
        let page: Int
    }

    var body: some View {
        let request = Request(query: query.trimmingCharacters(in: .whitespacesAndNewlines),
                              collection: collection, page: page)
        NavigationStack {
            List {
                if page > 0 { Button("Previous page") { page -= 1 } }
                ForEach(files.prefix(100), id: \.self) { item in FileLink(item: item) }
                if files.count > 100 { Button("Next page") { page += 1 } }
            }
            .overlay {
                if catalog.indexID == nil {
                    ContentUnavailableView("Import a JSON inventory in Settings", systemImage: "doc")
                } else if loading {
                    ProgressView("Searching files…")
                } else if let failure {
                    ContentUnavailableView("Search failed", systemImage: "exclamationmark.triangle",
                                           description: Text(failure))
                } else if files.isEmpty && page == 0 {
                    if request.query.isEmpty && collection == nil {
                        ContentUnavailableView("No indexed files", systemImage: "folder",
                            description: Text("In Files, tap Index filenames. Discovered files will appear here."))
                    } else {
                        ContentUnavailableView("No matching files", systemImage: "magnifyingglass",
                            description: Text("Try another filename or collection."))
                    }
                }
            }
            .navigationTitle("Search files")
            .searchable(text: $query, prompt: "Title, author, ISBN or path")
            .onChange(of: query) { _, _ in page = 0 }
            .onChange(of: collection) { _, _ in page = 0 }
            .toolbar {
                if !catalog.collections.isEmpty {
                    Menu {
                        Button("All collections") { collection = nil }
                        ForEach(catalog.collections, id: \.self) { group in
                            Button(group) { collection = group }
                        }
                    } label: {
                        Label(collection ?? "Collection", systemImage: collection == nil ?
                              "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                }
            }
            .task(id: request) {
                guard let id = catalog.indexID else { return }
                loading = true
                files = []
                failure = nil
                do {
                    if !request.query.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
                    let indices = request.collection.map { name in
                        catalog.books.indices.filter { catalog.books[$0].collection == name }
                    }
                    let matches = try await FileIndex.shared.search(id, query: request.query,
                                                                     page: request.page, sources: indices)
                    try Task.checkCancellation()
                    files = matches
                } catch {
                    if Task.isCancelled { return }
                    failure = error.localizedDescription
                }
                loading = false
            }
        }
    }
}

private struct FileLink: View {
    @EnvironmentObject private var catalog: CatalogStore
    @EnvironmentObject private var downloads: DownloadQueueStore
    let item: FileSelection

    var body: some View {
        NavigationLink {
            Form {
                if let citation = item.citation {
                    Section("Book") {
                        Text(citation.title).font(.headline)
                        Text(citation.summary).textSelection(.enabled)
                    }
                }
                Section("Indexed file") {
                    Text(item.path).textSelection(.enabled)
                    LabeledContent("Size", value: Storage.label(item.size))
                }
                Button(catalog.isSaved(item) ? "Remove from library" : "Save to library") {
                    catalog.toggleSaved(item)
                }
                if downloads.jobs.contains(where: { $0.bookID == item.id }) {
                    NavigationLink("View downloads") { DownloadQueueView() }
                } else {
                    Button("Download this file") { downloads.enqueue(item) }
                        .disabled(item.size == 0)
                }
            }
            .navigationTitle(item.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.displayTitle).font(.headline)
                    if let citation = item.citation {
                        Text(citation.summary).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if item.path != item.name {
                        Text((item.path as NSString).deletingLastPathComponent).lineLimit(2)
                    }
                    Text(Storage.label(item.size)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if catalog.isSaved(item) { Image(systemName: "bookmark.fill") }
            }
        }
    }
}

private struct BookRow: View {
    let book: Book
    let isSaved: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title)
                    .font(.headline)
                Text(book.authorSummary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if let language = book.language { Text(language) }
                    if let year = book.year { Text(String(year)) }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
            Spacer()
            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                .foregroundStyle(isSaved ? Color.accentColor : .secondary)
        }
        .padding(.vertical, 4)
    }
}

private struct BookDetailView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @EnvironmentObject private var downloads: DownloadQueueStore
    let book: Book

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(book.title)
                        .font(.largeTitle.bold())
                    Text(book.authorSummary)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    if let language = book.language { Label(language, systemImage: "globe") }
                    if let year = book.year { Label(String(year), systemImage: "calendar") }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)

                Button {
                    catalog.toggleSaved(book)
                } label: {
                    Label(
                        catalog.isSaved(book) ? "Remove from library" : "Save to library",
                        systemImage: catalog.isSaved(book) ? "bookmark.slash" : "bookmark"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Text("Open Files to index this inventory and choose individual files to download.")

                if let format = book.format { LabeledContent("Format", value: format.uppercased()) }
                if let fileName = book.fileName { LabeledContent("File", value: fileName) }
                if let collection = book.collection { LabeledContent("Collection", value: collection) }

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle("Book")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @EnvironmentObject private var downloads: DownloadQueueStore
    @State private var showingImporter = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Catalog") {
                    LabeledContent("Source", value: catalog.sourceName)
                    LabeledContent("Records", value: String(catalog.books.count))
                    Button("Import JSON manifest") {
                        catalog.status = "Waiting for Files to return a copy…"
                        showingImporter = true
                    }
                    .disabled(catalog.busy)
                    if catalog.busy { ProgressView() }
                    Text(catalog.status).font(.callout)
                    if let error = catalog.errorMessage {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    }
                    Text("You can also select a JSON file in Files and choose Share → Book Haven. A successful import replaces the current catalog. Index filenames in Files, then open Search.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let id = catalog.indexID {
                    Section("Book metadata") {
                        NavigationLink("Match titles and authors") { MetadataView(id: id) }
                    }
                }
                Section("Downloads") {
                    NavigationLink("Download queue") { DownloadQueueView() }
                    LabeledContent("Queued entries", value: String(downloads.jobs.count))
                }
                Section("About") {
                    LabeledContent("Book Haven", value: "iOS preview")
                    LabeledContent("Importer", value: "Native picker · 2")
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showingImporter) {
                ManifestPicker { url in
                    showingImporter = false
                    if let url { catalog.importManifest(from: url) }
                    else { catalog.status = "Selection cancelled." }
                }
                .interactiveDismissDisabled()
            }
        }
    }
}

private struct DownloadQueueView: View {
    @EnvironmentObject private var downloads: DownloadQueueStore

    var body: some View {
        List {
            if downloads.jobs.isEmpty {
                ContentUnavailableView("Queue is empty", systemImage: "arrow.down.circle", description: Text("Add a book with a torrent source from its detail page."))
            } else {
                ForEach(downloads.jobs) { job in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(job.title).font(.headline)
                        if job.status == .downloading || job.progress > 0 {
                            DownloadMeter(value: job.progress, size: job.selection?.size)
                        }
                        if let message = downloads.swarm[job.id] {
                            Text(message).font(.footnote).textSelection(.enabled)
                        }
                        if let error = job.errorMessage {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                        HStack {
                            Text(job.status.rawValue.capitalized).foregroundStyle(.secondary)
                            Spacer()
                            if job.status == .completed, let url = job.output {
                                ShareLink(item: url)
                            } else if job.status == .paused || job.status == .failed {
                                Button("Resume") { downloads.resume(job) }
                            } else if job.status == .queued || job.status == .downloading {
                                Button("Pause") { downloads.pause(job) }
                            }
                            Button("Remove", role: .destructive) { downloads.remove(job) }
                        }
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("Downloads")
    }
}

#Preview {
    ContentView()
        .environmentObject(CatalogStore())
        .environmentObject(DownloadQueueStore())
}

struct DownloadMeter: View {
    let value: Double
    let size: Int64?

    var body: some View {
        VStack(spacing: 4) {
            ProgressView(value: value)
            HStack {
                Text(value, format: .percent.precision(.fractionLength(1)))
                Spacer()
                if let size {
                    Text("\(Storage.label(Int64(Double(size) * value))) of \(Storage.label(size))")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}
