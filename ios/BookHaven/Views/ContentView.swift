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
                if catalog.books.isEmpty {
                    ContentUnavailableView(
                        "Your library is empty",
                        systemImage: "books.vertical",
                        description: Text("Books saved on iOS will appear here.")
                    )
                } else {
                    List(catalog.books) { book in
                        BookRow(book: book)
                    }
                }
            }
            .navigationTitle("Library")
        }
    }
}

private struct SearchView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List(catalog.search(query)) { book in
                BookRow(book: book)
            }
            .overlay {
                if catalog.search(query).isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Search books")
            .searchable(text: $query, prompt: "Title, author, or language")
        }
    }
}

private struct BookRow: View {
    let book: Book

    var body: some View {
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
        .padding(.vertical, 4)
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

