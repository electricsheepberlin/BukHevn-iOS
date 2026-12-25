import Foundation
import SQLite3

struct IndexError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Storage {
    static func available() throws -> Int64 {
        let values = try URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        guard let bytes = values.volumeAvailableCapacity else { throw IndexError("Storage unavailable.") }
        return Int64(bytes)
    }

    static func label(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func require(_ bytes: Int64, free: Int64) throws {
        guard bytes >= 0, free >= bytes, free - bytes >= 64 * 1024 * 1024 else {
            throw IndexError("Need \(label(bytes)) plus 64 MiB spare. Available: \(label(free)).")
        }
    }

    // Include SQLite row overhead and temporary journal space.
    static func estimate(bytes: Int64, files: Int64) -> Int64 {
        2 * (min(max(bytes, 0), 1 << 30) + min(max(files, 0), 10_000_000) * 256)
    }
}

struct FileSelection: Codable, Hashable, Identifiable {
    let catalog: UUID
    let source: Int
    let position: Int
    let path: String
    let size: Int64
    let hash: String
    var id: String { "\(hash):\(position)" }
    var name: String { String(path.split(separator: "/").last ?? "file") }
}

actor FileIndex {
    static let shared = FileIndex()
    private var database: OpaquePointer?
    private var current: UUID?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK || result == SQLITE_DONE else {
            throw IndexError(String(cString: sqlite3_errmsg(database)))
        }
    }

    private func sql(_ query: String) throws {
        try check(sqlite3_exec(database, query, nil, nil, nil))
    }

    private func open(_ id: UUID) throws {
        if current == id { return }
        if let database { sqlite3_close(database) }
        database = nil
        current = nil
        let root = URL.applicationSupportDirectory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent(id.uuidString + ".sqlite").path
        let result = sqlite3_open(path, &database)
        try check(result)
        try sql("""
            CREATE TABLE IF NOT EXISTS sources(source INTEGER PRIMARY KEY, hash TEXT, metadata BLOB, count INTEGER);
            CREATE TABLE IF NOT EXISTS files(source INTEGER, position INTEGER, path TEXT, size INTEGER,
                PRIMARY KEY(source,position)) WITHOUT ROWID;
            """)
        current = id
    }

    private func prepare(_ query: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(database, query, -1, &statement, nil))
        guard let statement else { throw IndexError("Could not prepare file index.") }
        return statement
    }

    func counts(_ id: UUID) throws -> [Int:Int] {
        try open(id)
        let statement = try prepare("SELECT source,count FROM sources")
        defer { sqlite3_finalize(statement) }
        var result = [Int:Int]()
        while true {
            let code = sqlite3_step(statement)
            if code != SQLITE_ROW { try check(code); return result }
            result[Int(sqlite3_column_int64(statement, 0))] = Int(sqlite3_column_int64(statement, 1))
        }
    }

    func add(_ id: UUID, source: Int, data: Data, expected: String?) throws -> Int {
        let torrent = try TorrentMetainfo(data: data)
        guard expected == nil || expected?.lowercased() == torrent.hex else {
            throw IndexError("Torrent hash differs from inventory.")
        }
        let bytes = torrent.files.reduce(Int64(data.count)) { $0 + Int64($1.path.joined(separator: "/").utf8.count + 128) }
        try Storage.require(bytes * 2, free: Storage.available())
        try open(id)
        try sql("BEGIN IMMEDIATE")
        do {
            let header = try prepare("INSERT INTO sources VALUES(?,?,?,?)")
            defer { sqlite3_finalize(header) }
            try check(sqlite3_bind_int64(header, 1, Int64(source)))
            try check(sqlite3_bind_text(header, 2, torrent.hex, -1, transient))
            try check(data.withUnsafeBytes { sqlite3_bind_blob(header, 3, $0.baseAddress, Int32(data.count), transient) })
            try check(sqlite3_bind_int64(header, 4, Int64(torrent.files.count)))
            try check(sqlite3_step(header))
            let row = try prepare("INSERT INTO files VALUES(?,?,?,?)")
            defer { sqlite3_finalize(row) }
            try check(sqlite3_bind_int64(row, 1, Int64(source)))
            for (i, file) in torrent.files.enumerated() {
                try Task.checkCancellation()
                try check(sqlite3_bind_int64(row, 2, Int64(i)))
                try check(sqlite3_bind_text(row, 3, file.path.joined(separator: "/"), -1, transient))
                try check(sqlite3_bind_int64(row, 4, file.length))
                try check(sqlite3_step(row))
                try check(sqlite3_reset(row))
            }
            try sql("COMMIT")
            return torrent.files.count
        } catch {
            try? sql("ROLLBACK")
            throw error
        }
    }

    func search(_ id: UUID, query: String, page: Int, sources: [Int]? = nil) throws -> [FileSelection] {
        try open(id)
        // Only integer inventory offsets enter SQL. Apply the filter before pagination.
        let scope = sources.map { " AND f.source IN (" + $0.map(String.init).joined(separator: ",") + ")" } ?? ""
        let statement = try prepare("""
            SELECT f.source,position,path,size,hash FROM files f JOIN sources USING(source)
            WHERE instr(lower(path),lower(?)) > 0\(scope) ORDER BY f.source,position LIMIT 101 OFFSET ?
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, query, -1, transient))
        try check(sqlite3_bind_int64(statement, 2, Int64(page * 100)))
        var rows = [FileSelection]()
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code != SQLITE_ROW { try check(code); return rows }
            rows.append(FileSelection(catalog: id, source: Int(sqlite3_column_int64(statement, 0)),
                position: Int(sqlite3_column_int64(statement, 1)), path: String(cString: sqlite3_column_text(statement, 2)),
                size: sqlite3_column_int64(statement, 3), hash: String(cString: sqlite3_column_text(statement, 4))))
        }
    }

    func metadata(_ item: FileSelection) throws -> Data {
        try open(item.catalog)
        let statement = try prepare("SELECT metadata FROM sources WHERE source=?")
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_int64(statement, 1, Int64(item.source)))
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else {
            throw IndexError("Missing cached metadata. Re-index this torrent.")
        }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }
}
