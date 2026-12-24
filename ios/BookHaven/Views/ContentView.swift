import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    var body: some View {
        TabView {
            LibraryView()
                .tabItem { Label("Library", systemImage: "books.vertical") }

            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }

            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}

private struct LibraryView: View {
    @EnvironmentObject private var catalog: CatalogStore

    var body: some View {
        NavigationStack {
            Group {
                if catalog.savedBooks.isEmpty {
                    ContentUnavailableView(
                        "No saved books",
                        systemImage: "books.vertical",
                        description: Text("Use the bookmark button on a book to save it here.")
                    )
                } else {
                    List(catalog.savedBooks) { book in
                        NavigationLink(value: book) {
                            BookRow(book: book, isSaved: true)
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
    @EnvironmentObject private var downloads: DownloadQueueStore
    @State private var query = ""
    @State private var selectedCollection: String?

    var body: some View {
        NavigationStack {
            List(catalog.search(query, collection: selectedCollection)) { book in
                NavigationLink(value: book) {
                    BookRow(book: book, isSaved: catalog.isSaved(book))
                }
                .swipeActions(edge: .leading) {
                    Button { downloads.enqueue(book) } label: { Label("Queue", systemImage: "arrow.down") }
                        .tint(.blue)
                }
            }
            .overlay {
                if catalog.search(query, collection: selectedCollection).isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Search books")
            .searchable(text: $query, prompt: "Title, author, or language")
            .toolbar {
                if !catalog.collections.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("All collections") { selectedCollection = nil }
                            ForEach(catalog.collections, id: \.self) { collection in
                                Button(collection) { selectedCollection = collection }
                            }
                        } label: {
                            Label("Collection", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                }
            }
            .navigationDestination(for: Book.self) { book in
                BookDetailView(book: book)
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

                Button {
                    downloads.enqueue(book)
                } label: {
                    Label("Add to download queue", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                if let format = book.format { LabeledContent("Format", value: format.uppercased()) }
                if let fileName = book.fileName { LabeledContent("File", value: fileName) }
                if let collection = book.collection { LabeledContent("Collection", value: collection) }

                Text("Queue entries are local until a torrent transfer engine is connected. Only download content you own or are authorized to access.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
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
                    Button("Import JSON manifest") { showingImporter = true }
                    Text("Accepts an array, or an object containing books, items, records, or releases. The manifest stays on this device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Downloads") {
                    NavigationLink("Download queue") { DownloadQueueView() }
                    LabeledContent("Queued entries", value: String(downloads.jobs.count))
                }
                Section("About") {
                    LabeledContent("Book Haven", value: "iOS preview")
                    LabeledContent("Version", value: "0.1.0")
                }
            }
            .navigationTitle("Settings")
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url): catalog.importManifest(from: url)
                case .failure(let error): catalog.errorMessage = error.localizedDescription
                }
            }
            .alert("Import failed", isPresented: Binding(get: { catalog.errorMessage != nil }, set: { if !$0 { catalog.errorMessage = nil } })) {
                Button("OK", role: .cancel) { catalog.errorMessage = nil }
            } message: { Text(catalog.errorMessage ?? "") }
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
                            ProgressView(value: job.progress)
                        }
                        if let error = job.errorMessage {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                        HStack {
                            Text(job.status.rawValue.capitalized).foregroundStyle(.secondary)
                            Spacer()
                            if job.status == .paused || job.status == .failed {
                                Button("Resume") { downloads.resume(job) }
                            } else if job.status == .queued {
                                Button("Pause") { downloads.pause(job) }
                            }
                            Button("Remove", role: .destructive) { downloads.remove(job) }
                        }
                    }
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
}
