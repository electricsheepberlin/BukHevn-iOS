import Foundation
import Combine

@MainActor
final class CatalogStore: ObservableObject {
    private let repository: TorrentCatalogRepository
    private let savedBookIDsKey = "bookHaven.savedBookIDs"

    @Published private(set) var books: [Book] = []
    @Published private(set) var savedBookIDs: Set<String>
    @Published var errorMessage: String?
    @Published private(set) var sourceName = "Bundled catalog"

    init(repository: TorrentCatalogRepository = TorrentCatalogRepository()) {
        self.repository = repository
        self.savedBookIDs = Set(UserDefaults.standard.stringArray(forKey: savedBookIDsKey) ?? [])
        loadCatalog()
    }

    func importManifest(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        do {
            let data = try Data(contentsOf: url)
            if accessed { url.stopAccessingSecurityScopedResource() }
            let repository = repository
            let sourceName = url.lastPathComponent
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    let imported = try repository.loadBooks(from: data)
                    await MainActor.run {
                        self?.books = imported
                        self?.sourceName = sourceName
                        self?.errorMessage = nil
                    }
                } catch {
                    await MainActor.run { self?.errorMessage = error.localizedDescription }
                }
            }
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            errorMessage = error.localizedDescription
        }
    }

    func search(_ query: String) -> [Book] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return books }
        return books.filter { $0.searchableText.localizedCaseInsensitiveContains(normalized) }
    }

    func search(_ query: String, collection: String?) -> [Book] {
        search(query).filter { collection == nil || $0.collection == collection }
    }

    var savedBooks: [Book] {
        books.filter { savedBookIDs.contains($0.id) }
    }

    var collections: [String] {
        Array(Set(books.compactMap(\.collection))).sorted()
    }

    func isSaved(_ book: Book) -> Bool {
        savedBookIDs.contains(book.id)
    }

    func toggleSaved(_ book: Book) {
        if savedBookIDs.contains(book.id) {
            savedBookIDs.remove(book.id)
        } else {
            savedBookIDs.insert(book.id)
        }
        UserDefaults.standard.set(Array(savedBookIDs), forKey: savedBookIDsKey)
    }

    private func loadCatalog() {
        do {
            books = try repository.loadBooks()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

