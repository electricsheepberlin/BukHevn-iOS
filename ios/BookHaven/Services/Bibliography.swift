import Foundation
import zlib

struct Citation: Codable, Hashable {
    let title: String
    let author: String
    let year: String
    let language: String
    let format: String
    let isbn: String

    var summary: String {
        [author, year, language, format, isbn].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

enum Bibliography {
    typealias Row = [String: Any]
    static let shard = #"^(aarecords__[0-9]{1,4}\.jsonl?(\.gz)?|allthethings\.(libgenrs_(fiction|updated)\.[0-9]{5}|annas_archive_meta__aacid__zlib3_files\.00000)\.dat\.gz|.*zlib3_records.*\.jsonl?(\.gz)?)$"#

    static func digest(_ input: String) -> String? {
        let value = input.lowercased()
        let key = value.hasPrefix("md5:") ? String(value.dropFirst(4)) : value
        return key.utf8.count == 32 && key.allSatisfy(\.isHexDigit) ? key : nil
    }

    static func key(for name: String) -> String? {
        if name.hasPrefix("aacid__zlib3_files__") {
            let parts = name.components(separatedBy: "__")
            guard parts.count == 5, parts[3].allSatisfy(\.isNumber), !parts[3].isEmpty else { return nil }
            return "z:" + parts[3]
        }
        let tokens = name.split(whereSeparator: { !$0.isHexDigit }).filter { $0.count == 32 }
        return tokens.count == 1 ? digest(String(tokens[0])) : nil
    }

    static func text(_ value: Any?) -> String {
        if let list = value as? [String] { return String(list.joined(separator: ", ").prefix(4096)) }
        let raw = value as? String ?? (value as? NSNumber)?.stringValue ?? ""
        return String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4096))
    }

    static func record(_ row: Row) -> (key: String, hash: String, citation: Citation?, filename: String)? {
        let source = row["_source"] as? Row ?? row
        let data = source["file_unified_data"] as? Row ?? source["metadata"] as? Row ?? source
        if let name = row["aacid"] as? String, let key = key(for: name), key.hasPrefix("z:"),
           key == "z:" + text(row["primary_id"]), let hash = digest(text(row["md5"])) {
            return (key, hash, nil, name)
        }
        let title = text(data["title_best"] ?? data["title"])
        guard !title.isEmpty else { return nil }
        let ids = data["identifiers_unified"] as? Row
        let book = Citation(title: title, author: text(data["author_best"] ?? data["author"] ?? data["authors"]),
            year: text(data["year_best"] ?? data["year"]),
            language: text(data["most_likely_language_codes"] ?? data["language_codes"] ?? data["language"]),
            format: text(data["extension_best"] ?? data["extension"] ?? data["format"]),
            isbn: text(ids?["isbn"] ?? data["isbn"] ?? data["isbns"]))
        if let id = data["zlibrary_id"] {
            guard let hash = digest(text(data["md5_reported"])) else { return nil }
            return ("z:" + text(id), hash, book, "")
        }
        let hashes = Set([source["md5"], source["id"], row["_id"], data["md5"]].compactMap { digest(text($0)) })
        guard hashes.count == 1, let hash = hashes.first else { return nil }
        return (hash, hash, book, "")
    }

    static func read(_ url: URL, consume: (Row) throws -> Void) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let file = gzopen(url.path, "rb") else { throw IndexError("Unable to open metadata.") }
        defer { gzclose(file) }
        var buffer = [UInt8](repeating: 0, count: 65536)
        var line = Data()
        var columns = [String]()
        var array = false, csv = false, started = false, quoted = false, escape = false

        func parseLine() throws {
            defer { line.removeAll(keepingCapacity: true) }
            guard !line.isEmpty else { return }
            if !csv {
                guard let row = try JSONSerialization.jsonObject(with: line) as? Row else {
                    throw IndexError("Expected a JSON object per line.")
                }
                try consume(row)
                return
            }
            guard let value = String(data: line, encoding: .utf8) else { throw IndexError("Invalid CSV encoding.") }
            var fields = [String]()
            var field = ""
            var inside = false, escaped = false
            var chars = value[...]
            while let ch = chars.popFirst() {
                if escaped { field.append(ch); escaped = false }
                else if ch == "\\" && inside { escaped = true }
                else if ch == "\"" {
                    if inside && chars.first == "\"" { field.append(ch); chars.removeFirst() }
                    else { inside.toggle() }
                } else if ch == "," && !inside { fields.append(field); field = "" }
                else { field.append(ch) }
            }
            fields.append(field)
            if columns.isEmpty {
                columns = fields.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\u{60}")).lowercased() }
                guard columns.contains("md5"), Set(columns).count == columns.count else {
                    throw IndexError("Expected a CSV header with an MD5 column.")
                }
            } else {
                guard fields.count == columns.count else { throw IndexError("Invalid metadata column count.") }
                var row = Row()
                for (key, field) in zip(columns, fields) { row[key] = field }
                try consume(row)
            }
        }
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { gzread(file, $0.baseAddress, UInt32($0.count)) }
            guard count >= 0 else { throw IndexError("Corrupt compressed metadata.") }
            if count == 0 { break }
            try autoreleasepool {
                for byte in buffer.prefix(Int(count)) {
                    if !started {
                        if [9,10,13,32,239,187,191].contains(byte) { continue }
                        started = true
                        array = byte == 91
                        csv = !array && byte != 123
                    }
                    if !array && !quoted && (byte == 10 || byte == 13) {
                        try parseLine()
                        continue
                    }
                    if escape { escape = false }
                    else if quoted && byte == 92 { escape = true }
                    else if byte == 34 { quoted.toggle() }
                    line.append(byte)
                    if line.count > (array ? 32 : 8) * 1024 * 1024 {
                        throw IndexError("Metadata record too large. Use JSON Lines for large catalogs.")
                    }
                }
            }
        }
        var code: Int32 = 0
        _ = gzerror(file, &code)
        guard code == Z_OK || code == Z_STREAM_END, !quoted else { throw IndexError("Incomplete metadata file.") }
        if array {
            guard let rows = try JSONSerialization.jsonObject(with: line) as? [Row] else {
                throw IndexError("Expected an array of book records.")
            }
            for row in rows { try consume(row) }
        } else { try parseLine() }
    }
}
