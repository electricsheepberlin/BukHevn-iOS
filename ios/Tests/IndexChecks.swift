import Foundation

@main
struct IndexChecks {
    static func main() async throws {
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
        print("Storage, piece boundaries, metadata, SQLite search and integrity checks passed")
    }
}
