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

    @Published var status = "Ready to import."
    @Published private(set) var busy = false
    @Published private(set) var revision = 0
    @Published private(set) var indexID: UUID?
    private var restoration: Task<Void, Never>?

    private struct Snapshot: Codable {
        let name: String
        let books: [Book]
        var indexID: UUID?

        static var location: URL {
            URL.applicationSupportDirectory.appendingPathComponent("Catalog.json")
        }

        static func restore() throws -> Snapshot? {
            guard FileManager.default.fileExists(atPath: location.path) else { return nil }
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: location))
        }

        func save() throws {
            try FileManager.default.createDirectory(at: Self.location.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(self).write(to: Self.location, options: .atomic)
        }
    }

    init(repository: TorrentCatalogRepository = TorrentCatalogRepository()) {
        self.repository = repository
        self.savedBookIDs = Set(UserDefaults.standard.stringArray(forKey: savedBookIDsKey) ?? [])
        loadCatalog()
        restoration = Task {
            do {
                let restored = try await Task.detached { try Snapshot.restore() }.value
                if let saved = restored {
                    apply(saved)
                    status = "Restored \(saved.books.count) records."
                }
            } catch {
                errorMessage = "Could not restore the saved catalog. \(error.localizedDescription)"
            }
        }
    }

    private func apply(_ snapshot: Snapshot) {
        indexID = snapshot.indexID ?? UUID(uuidString: "00000000-0000-0000-0000-000000000011")
        books = snapshot.books
        sourceName = snapshot.name
        revision += 1
        errorMessage = nil
    }

    func importManifest(from url: URL) {
        guard !busy else {
            errorMessage = "Another import is running. Please open \(url.lastPathComponent) again when it finishes."
            return
        }
        busy = true
        let name = url.lastPathComponent
        status = "Received \(name)…"
        Task {
            defer { busy = false }
            await restoration?.value
            errorMessage = nil
            do {
                status = "Reading \(name)…"
                let data = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url, options: .mappedIfSafe)
                }.value
                let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
                status = "Parsing \(name) (\(size))…"
                let repository = self.repository
                let snapshot = try await Task.detached(priority: .userInitiated) {
                    Snapshot(name: name, books: try repository.loadBooks(from: data), indexID: UUID())
                }.value
                status = "Saving \(snapshot.books.count) records…"
                try await Task.detached { try snapshot.save() }.value
                apply(snapshot)
                status = "Imported \(books.count) records from \(name)."
            } catch {
                let details = error as NSError
                errorMessage = "\(status) \(details.localizedDescription) (\(details.domain) \(details.code))"
                status = "Import failed. Current catalog unchanged."
            }
        }
    }

    @Published private(set) var savedFiles: [FileSelection] = {
        guard let data = UserDefaults.standard.data(forKey: "bookHaven.savedFiles") else { return [] }
        return (try? JSONDecoder().decode([FileSelection].self, from: data)) ?? []
    }()

    func isSaved(_ file: FileSelection) -> Bool {
        savedFiles.contains { $0.id == file.id }
    }

    func toggleSaved(_ file: FileSelection) {
        if isSaved(file) {
            savedFiles.removeAll { $0.id == file.id }
        } else {
            savedFiles.append(file)
        }
        if let data = try? JSONEncoder().encode(savedFiles) {
            UserDefaults.standard.set(data, forKey: "bookHaven.savedFiles")
        }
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

