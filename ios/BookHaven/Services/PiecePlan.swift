import Foundation

struct PiecePlan {
    let start: Int
    let length: Int
    let width: Int
    var indices: ClosedRange<Int> { (start / width)...((start + length - 1) / width) }
    func bytes(in index: Int, count: Int) -> Range<Int> {
        let base = index * width
        return max(0, start - base)..<min(count, start + length - base)
    }
}

struct MetadataPart: Identifiable {
    let file: FileSelection
    let bytes: Int64
    let kind: Kind
    var id: String { file.id }

    enum Kind: String {
        case records = "Book records"
        case experimental = "Experimental • requires CSV headers with MD5 and title"
        case map = "Z-Library 3 file map • also requires separate records"
        case zTitles = "Z-Library 3 records • also requires a file map"
    }

    static func list(_ torrent: TorrentMetainfo, catalog: UUID) -> [MetadataPart] {
        let hash = torrent.hex
        return torrent.files.enumerated().compactMap { i, entry -> MetadataPart? in
            guard entry.length > 0, let name = entry.path.last else { return nil }
            let kind: Kind
            if name == "allthethings.zlib_book.00000.dat.gz" {
                kind = .experimental
            } else {
                guard name.range(of: Bibliography.shard, options: .regularExpression) != nil else { return nil }
                if name.contains("zlib3_files") { kind = .map }
                else if name.contains("zlib3_records") { kind = .zTitles }
                else { kind = .records }
            }
            let file = FileSelection(catalog: catalog, source: -1, position: i,
                path: entry.path.joined(separator: "/"), size: entry.length, hash: hash)
            let width = Int64(torrent.pieceLength)
            let end = entry.offset + entry.length
            let padding = (width - end % width) % width
            let bytes = entry.length + entry.offset % width + min(padding, torrent.length - end)
            return MetadataPart(file: file, bytes: bytes, kind: kind)
        }.sorted { $0.bytes < $1.bytes }
    }
}

struct MetadataNeeds {
    let records: Bool
    let map: Bool
    let zTitles: Bool
    let sources: Int
    let completed: Set<String>

    func needs(_ part: MetadataPart) -> Bool {
        guard !completed.contains(part.id) else { return false }
        switch part.kind {
        case .records, .experimental: return records
        case .map: return map
        case .zTitles: return zTitles
        }
    }
}
