import Foundation
import zlib

@main
struct IndexChecks {
    static func main() async throws {
        let unknown = try TrackerReply.http(Data("d5:peers0:e".utf8))
        precondition(unknown.seeders == nil && unknown.peers.isEmpty)
        let zeroSeeds = try TrackerReply.http(Data("d8:completei0e5:peers0:e".utf8))
        precondition(zeroSeeds.seeders == 0)
        let peer = Data([192, 0, 2, 1, 26, 225])
        let http = try TrackerReply.http(Data("d8:completei7e5:peers6:".utf8) + peer + Data([101]))
        let packet = Data([0,0,0,1, 0,0,0,42, 0,0,0,60, 0,0,0,99, 0,0,0,9]) + peer
        let udp = try TrackerReply.udp(packet, transaction: 42)
        precondition(udp.seeders == 9 && http.seeders == 7)
        var swarm = Swarm()
        swarm.add(udp)
        swarm.add(http)
        precondition(swarm.peers.count == 1 && swarm.seeds == 9 && swarm.replies == 2)
        do {
            _ = try TrackerReply.udp(packet, transaction: 41)
            fatalError("Accepted unrelated UDP reply")
        } catch is TorrentEngineError {}
        do {
            _ = try TrackerReply.http(Data("d14:failure reason6:deniede".utf8))
            fatalError("Accepted rejected announce")
        } catch is IndexError {}
        let spare: Int64 = 64 * 1024 * 1024
        try Storage.require(10, free: spare + 10)
        do {
            try Storage.require(11, free: spare + 10)
            fatalError("Accepted insufficient space")
        } catch is IndexError {}
        precondition(Storage.estimate(bytes: 1000, files: 2) == 3024)

        let bytes = Data("abcdefghijklmnop".utf8)
        for start in bytes.indices {
            for length in 1...(bytes.count - start) {
                let plan = PiecePlan(start: start, length: length, width: 4)
                var output = Data()
                for index in plan.indices {
                    let piece = bytes.subdata(in: index*4..<(index*4+4))
                    let slice = plan.bytes(in: index, count: piece.count)
                    precondition(!slice.isEmpty)
                    output.append(piece[slice])
                }
                precondition(output == bytes[start..<(start+length)])
            }
        }

        let fixture = Data(("d4:infod5:filesld6:lengthi3e4:pathl5:a.txteed6:lengthi5e4:pathl5:b.txteee" +
            "4:name3:set12:piece lengthi4e6:pieces40:" + String(repeating: "x", count: 40) + "ee").utf8)
        let id = UUID()
        let shard = "aarecords__0.json.gz"
        let partial = String(decoding: fixture, as: UTF8.self)
            .replacingOccurrences(of: "i5e4:pathl5:b.txt", with: "i4e4:pathl\(shard.utf8.count):\(shard)")
        let parts = MetadataPart.list(try TorrentMetainfo(data: Data(partial.utf8)), catalog: id)
        precondition(parts.count == 1 && parts[0].file.position == 1)
        precondition(parts[0].file.size == 4 && parts[0].bytes == 7)
        let store = FileIndex()
        let empty = try await store.search(id, query: "", page: 0)
        precondition(empty.isEmpty)
        let count = try await store.add(id, source: 0, data: fixture, expected: nil)
        precondition(count == 2)
        let reopened = FileIndex()
        let hits = try await reopened.search(id, query: "B.TXT", page: 0)
        precondition(hits.count == 1 && hits[0].position == 1 && hits[0].size == 5)
        let all = try await reopened.search(id, query: "", page: 0)
        precondition(all.map { $0.path } == ["a.txt", "b.txt"])
        let parent = try await reopened.search(id, query: "set", page: 0)
        precondition(parent.isEmpty)
        let excluded = try await reopened.search(id, query: "txt", page: 0, sources: [1])
        precondition(excluded.isEmpty)
        let cached = try await reopened.metadata(hits[0])
        precondition(cached == fixture)
        do {
            _ = try await store.add(id, source: 1, data: fixture, expected: "wrong")
            fatalError("Accepted hash mismatch")
        } catch is IndexError {}
        let md5 = String(repeating: "a", count: 32)
        let named = String(decoding: fixture, as: UTF8.self)
            .replacingOccurrences(of: "5:a.txt", with: "38:\(md5)-b.pdf")
        _ = try await store.add(id, source: 1, data: Data(named.utf8), expected: nil)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let record = """
        {"_source":{"id":"md5:\(md5)","file_unified_data":{"title_best":"North Wind","author_best":"Alice Example","identifiers_unified":{"isbn":["98765"]}}}}
        """
        guard let gz = gzopen(url.path, "wb") else { fatalError("gzip fixture") }
        gzputs(gz, record)
        gzclose(gz)
        let before = try await store.metadataNeeds(id)
        let missing = try await store.missingTitleSources(id)
        precondition(missing == [1])
        precondition(MetadataFamily.identify("pilimi-zlib-1-123.torrent") == .zlib)
        precondition(MetadataFamily.identify("LibGen.rs non-fiction") == .nonfiction)
        precondition(MetadataFamily.identify("libgenrs_fiction") == .fiction)
        precondition(MetadataFamily.identify("unknown.torrent") == nil)
        let zName = "allthethings.zlib_book.00000.dat.gz"
        let zData = partial.replacingOccurrences(of: "\(shard.utf8.count):\(shard)", with: "\(zName.utf8.count):\(zName)")
        let zParts = MetadataPart.list(try TorrentMetainfo(data: Data(zData.utf8)), catalog: id)
        precondition(zParts.count == 1)
        precondition(before.suggestions(parts + zParts, families: [.zlib]) == [zParts[0].id])
        precondition(before.suggestions(parts + zParts, families: [.fiction]).isEmpty)
        precondition(before.needs(parts[0]) && !before.map && !before.zTitles)
        _ = try await store.importTitles(id, url: url, part: parts[0].id) { _ in }
        let after = try await reopened.metadataNeeds(id)
        let remaining = try await reopened.missingTitleSources(id)
        precondition(remaining.isEmpty && after.suggestions(zParts, families: [.zlib]).isEmpty)
        precondition(!after.records && after.completed.contains(parts[0].id))
        for term in ["north", "ALICE", "98765", md5] {
            let found = try await reopened.search(id, query: term, page: 0)
            precondition(found.count == 1 && found[0].position == 0 && found[0].source == 1)
            precondition(found[0].citation?.title == "North Wind")
        }
        try Data("md5,title,author\n\(md5),\"New, title\",Bob\nbroken".utf8).write(to: url)
        do {
            _ = try await store.importTitles(id, url: url, part: "bad") { _ in }
            fatalError("Accepted malformed CSV")
        } catch is IndexError {}
        let rollback = try await reopened.metadataNeeds(id)
        precondition(!rollback.completed.contains("bad"))
        let retained = try await reopened.search(id, query: "North", page: 0)
        precondition(retained.count == 1)
        try Data("md5,title,author\n\(md5),\"New, title\",Bob".utf8).write(to: url)
        _ = try await store.importTitles(id, url: url) { _ in }
        let updated = try await reopened.search(id, query: "Bob", page: 0)
        precondition(updated.first?.citation?.title == "New, title")
        print("Storage, piece boundaries, metadata, SQLite search and integrity checks passed")
    }
}
