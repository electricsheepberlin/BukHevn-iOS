import Foundation

protocol CatalogRepository {
    func loadBooks() throws -> [Book]
    func loadBooks(from data: Data) throws -> [Book]
}

extension CatalogRepository {
    func loadBooks(from data: Data) throws -> [Book] {
        try JSONDecoder().decode([Book].self, from: data)
    }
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

struct TorrentCatalogRepository: CatalogRepository {
    func loadBooks() throws -> [Book] {
        try LocalCatalogRepository().loadBooks()
    }

    func loadBooks(from data: Data) throws -> [Book] {
        let root = try JSONSerialization.jsonObject(with: data)
        let rows: [[String: Any]]
        if let array = root as? [[String: Any]] {
            rows = array
        } else if let object = root as? [String: Any], let key = ["books", "items", "records", "releases", "torrents", "torrent_records"].first(where: { object[$0] != nil }), let array = object[key] as? [[String: Any]] {
            rows = array
        } else {
            throw CatalogRepositoryError.invalidManifest
        }

        let books = rows.compactMap(Self.book(from:))
        guard !books.isEmpty else { throw CatalogRepositoryError.emptyManifest }
        return books
    }

    private static func book(from row: [String: Any]) -> Book? {
        let title = string(row, keys: ["title", "name", "book_title", "display_name", "filename", "file_name"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let title, !title.isEmpty else { return nil }
        let hash = string(row, keys: ["infoHash", "info_hash", "btih", "hash"])?.lowercased()
        let authors: [String]
        if let values = row["authors"] as? [String] { authors = values }
        else if let author = string(row, keys: ["author", "authors"]) { authors = [author] }
        else { authors = [] }
        let identity = string(row, keys: ["id", "md5"]) ?? hash ?? "\(title)|\(authors.joined(separator: ","))"
        return Book(
            id: identity,
            title: title,
            authors: authors,
            language: string(row, keys: ["language", "lang"]),
            year: integer(row, keys: ["year", "出版年"]),
            format: string(row, keys: ["format", "extension"]),
            infoHash: hash,
            torrentURL: string(row, keys: ["magnet_link", "magnet", "magnetURI", "torrentURL", "torrent_url", "url"]).flatMap(URL.init(string:)),
            fileName: string(row, keys: ["fileName", "file_name", "path", "display_name"]),
            fileSize: integer64(row, keys: ["fileSize", "file_size", "data_size", "torrent_size", "size"]),
            fileIndex: integer(row, keys: ["fileIndex", "file_index", "index"]),
            collection: string(row, keys: ["collection", "group", "group_name", "top_level_group_name"]),
            manifestURL: string(row, keys: ["torrentURL", "torrent_url", "url"]).flatMap(URL.init(string:)),
            manifestBytes: integer64(row, keys: ["torrent_size"]),
            fileCount: integer64(row, keys: ["num_files"]),
            metadataSource: (row["obsolete"] as? Bool != true) && (row["is_metadata"] as? Bool == true ||
                title.hasPrefix("aa_derived_mirror_metadata_") || title.hasPrefix("aarecords__"))
        )
    }

    private static func string(_ row: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = row[key] as? String { return value }
            if let value = row[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    private static func integer(_ row: [String: Any], keys: [String]) -> Int? {
        integer64(row, keys: keys).map(Int.init)
    }

    private static func integer64(_ row: [String: Any], keys: [String]) -> Int64? {
        for key in keys {
            if let value = row[key] as? NSNumber { return value.int64Value }
            if let value = row[key] as? String, let number = Int64(value) { return number }
        }
        return nil
    }
}

enum CatalogRepositoryError: LocalizedError {
    case catalogNotFound
    case invalidManifest
    case emptyManifest

    var errorDescription: String? {
        switch self {
        case .catalogNotFound: "The local catalog is not included in this build."
        case .invalidManifest: "The selected JSON file is not a supported book or torrent manifest."
        case .emptyManifest: "The selected manifest did not contain any book records."
        }
    }
}

