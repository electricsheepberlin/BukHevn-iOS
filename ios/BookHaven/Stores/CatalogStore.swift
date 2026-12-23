import Foundation

@MainActor
final class CatalogStore: ObservableObject {
    @Published private(set) var books: [Book] = []
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?

    init() {
        loadLocalCatalog()
    }

    func search(_ query: String) -> [Book] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return books }
        return books.filter { $0.searchableText.localizedCaseInsensitiveContains(normalized) }
    }

    private func loadLocalCatalog() {
        guard let url = Bundle.main.url(forResource: "books", withExtension: "json") else {
            errorMessage = "The local catalog is not included in this build."
            return
        }

        do {
            books = try JSONDecoder().decode([Book].self, from: Data(contentsOf: url))
        } catch {
            errorMessage = "Could not read the local catalog."
        }
    }
}

