import Foundation

protocol CatalogRepository {
    func loadBooks() throws -> [Book]
}

struct LocalCatalogRepository: CatalogRepository {
    private let bundle: Bundle

    init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    func loadBooks() throws -> [Book] {
        guard let url = bundle.url(forResource: "books", withExtension: "json") else {
            throw CatalogRepositoryError.catalogNotFound
        }
        return try JSONDecoder().decode([Book].self, from: Data(contentsOf: url))
    }
}

enum CatalogRepositoryError: LocalizedError {
    case catalogNotFound

    var errorDescription: String? {
        "The local catalog is not included in this build."
    }
}

