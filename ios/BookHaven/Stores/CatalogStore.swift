import Foundation
import Combine

@MainActor
final class CatalogStore: ObservableObject {
    private let repository: CatalogRepository
    private let savedBookIDsKey = "bookHaven.savedBookIDs"

    @Published private(set) var books: [Book] = []
    @Published private(set) var savedBookIDs: Set<String>
    @Published var errorMessage: String?

    init(repository: CatalogRepository = LocalCatalogRepository()) {
        self.repository = repository
        self.savedBookIDs = Set(UserDefaults.standard.stringArray(forKey: savedBookIDsKey) ?? [])
        loadCatalog()
    }

    func search(_ query: String) -> [Book] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return books }
        return books.filter { $0.searchableText.localizedCaseInsensitiveContains(normalized) }
    }

    var savedBooks: [Book] {
        books.filter { savedBookIDs.contains($0.id) }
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

