import SwiftUI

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
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List(catalog.search(query)) { book in
                NavigationLink(value: book) {
                    BookRow(book: book, isSaved: catalog.isSaved(book))
                }
            }
            .overlay {
                if catalog.search(query).isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Search books")
            .searchable(text: $query, prompt: "Title, author, or language")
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

                Text("Book downloads will be connected to the Book Haven service in a later milestone.")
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
    var body: some View {
        NavigationStack {
            Form {
                Section("Catalog") {
                    LabeledContent("Source", value: "Local starter catalog")
                    LabeledContent("Sync", value: "Not connected")
                }
                Section("About") {
                    LabeledContent("Book Haven", value: "iOS preview")
                    LabeledContent("Version", value: "0.1.0")
                }
            }
            .navigationTitle("Settings")
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(CatalogStore())
}
