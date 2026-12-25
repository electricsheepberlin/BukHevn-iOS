import Foundation

struct Book: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let authors: [String]
    let language: String?
    let year: Int?
    let format: String?
    let infoHash: String?
    let torrentURL: URL?
    let fileName: String?
    let fileSize: Int64?
    let fileIndex: Int?
    let collection: String?

    var manifestURL: URL?
    var manifestBytes: Int64?
    var fileCount: Int64?
    var metadataSource: Bool?

    var authorSummary: String {
        authors.isEmpty ? "Unknown author" : authors.joined(separator: ", ")
    }

    var searchableText: String {
        [title, authorSummary, language ?? "", year.map(String.init) ?? "", format ?? "", collection ?? ""]
            .joined(separator: " ")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    }

    var hasDownloadSource: Bool { infoHash != nil || torrentURL != nil }
}

