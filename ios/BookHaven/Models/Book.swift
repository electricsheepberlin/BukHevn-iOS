import Foundation

struct Book: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let authors: [String]
    let language: String?
    let year: Int?

    var authorSummary: String {
        authors.isEmpty ? "Unknown author" : authors.joined(separator: ", ")
    }

    var searchableText: String {
        [title, authorSummary, language ?? "", year.map(String.init) ?? ""]
            .joined(separator: " ")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    }
}

