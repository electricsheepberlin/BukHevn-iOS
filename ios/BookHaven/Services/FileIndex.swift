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
    var citation: Citation?
    var displayTitle: String { citation?.title ?? name }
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
        try sql("""
            CREATE TABLE IF NOT EXISTS imported(part TEXT PRIMARY KEY, sources INTEGER);
            CREATE TABLE IF NOT EXISTS keyed(source INTEGER PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS links(source INTEGER,position INTEGER,k TEXT,name TEXT,
                PRIMARY KEY(source,position)) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS link_key ON links(k);
            CREATE TABLE IF NOT EXISTS titles(k TEXT PRIMARY KEY,digest TEXT,info TEXT,terms TEXT,conflict INTEGER);
            CREATE TABLE IF NOT EXISTS maps(k TEXT PRIMARY KEY,digest TEXT,name TEXT,conflict INTEGER);
            CREATE VIEW IF NOT EXISTS resolved AS
                SELECT l.source,l.position,t.info,t.terms FROM links l JOIN titles t USING(k)
                LEFT JOIN maps m USING(k)
                WHERE t.conflict=0 AND (l.name='' OR (m.name=l.name AND m.digest=t.digest AND m.conflict=0));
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
            SELECT f.source,f.position,path,size,hash,t.info FROM files f JOIN sources USING(source)
            LEFT JOIN links l ON l.source=f.source AND l.position=f.position
            LEFT JOIN maps m ON m.k=l.k
            LEFT JOIN titles t ON t.k=l.k AND t.conflict=0
                AND (l.name='' OR (m.name=l.name AND m.digest=t.digest AND m.conflict=0))
            WHERE (instr(lower(path),lower(?1)) > 0 OR instr(t.terms,?1)>0)\(scope) ORDER BY f.source,f.position LIMIT 101 OFFSET ?
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, query.lowercased(), -1, transient))
        try check(sqlite3_bind_int64(statement, 2, Int64(page * 100)))
        var rows = [FileSelection]()
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code != SQLITE_ROW { try check(code); return rows }
            var citation: Citation?
            if let info = sqlite3_column_text(statement, 5) {
                citation = try JSONDecoder().decode(Citation.self, from: Data(String(cString: info).utf8))
            }
            rows.append(FileSelection(catalog: id, source: Int(sqlite3_column_int64(statement, 0)),
                position: Int(sqlite3_column_int64(statement, 1)), path: String(cString: sqlite3_column_text(statement, 2)),
                size: sqlite3_column_int64(statement, 3), hash: String(cString: sqlite3_column_text(statement, 4)), citation: citation))
        }
    }


    func shards(_ id: UUID) throws -> [FileSelection] {
        try open(id)
        let stmt = try prepare("""
            SELECT f.source,position,path,size,hash FROM files f JOIN sources USING(source)
            WHERE path LIKE '%aarecords__%' OR path LIKE '%allthethings.%' OR path LIKE '%zlib3_records%'
            """)
        defer { sqlite3_finalize(stmt) }
        var result = [FileSelection]()
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(stmt)
            if code != SQLITE_ROW { try check(code); return result }
            let item = FileSelection(catalog: id, source: Int(sqlite3_column_int64(stmt, 0)),
                position: Int(sqlite3_column_int64(stmt, 1)), path: String(cString: sqlite3_column_text(stmt, 2)),
                size: sqlite3_column_int64(stmt, 3), hash: String(cString: sqlite3_column_text(stmt, 4)))
            if item.name.range(of: Bibliography.shard, options: .regularExpression) != nil { result.append(item) }
        }
    }

    // Backfill build 13 databases once per torrent. The original file positions stay unchanged.
    private func buildKeys() throws {
        let files = try prepare("""
            SELECT source,position,path FROM files WHERE source NOT IN (SELECT source FROM keyed)
            """)
        defer { sqlite3_finalize(files) }
        let insert = try prepare("INSERT INTO links VALUES(?,?,?,?)")
        defer { sqlite3_finalize(insert) }
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(files)
            if code != SQLITE_ROW { try check(code); break }
            let path = String(cString: sqlite3_column_text(files, 2))
            let name = String(path.split(separator: "/").last ?? "")
            guard let key = Bibliography.key(for: name) else { continue }
            try check(sqlite3_bind_int64(insert, 1, sqlite3_column_int64(files, 0)))
            try check(sqlite3_bind_int64(insert, 2, sqlite3_column_int64(files, 1)))
            try check(sqlite3_bind_text(insert, 3, key, -1, transient))
            try check(sqlite3_bind_text(insert, 4, key.hasPrefix("z:") ? name : "", -1, transient))
            try check(sqlite3_step(insert))
            try check(sqlite3_reset(insert))
        }
        try sql("INSERT OR IGNORE INTO keyed SELECT source FROM sources")
    }

    // Source numbers are positions in the original manifest, including unindexed gaps.
    func missingTitleSources(_ id: UUID) throws -> [Int] {
        try open(id)
        let statement = try prepare("""
            SELECT source FROM sources s WHERE EXISTS (
                SELECT 1 FROM links l WHERE l.source=s.source AND l.k < 'z:'
                AND NOT EXISTS (SELECT 1 FROM titles t WHERE t.k=l.k))
            """)
        defer { sqlite3_finalize(statement) }
        var result = [Int]()
        while true {
            let code = sqlite3_step(statement)
            if code != SQLITE_ROW { try check(code); return result }
            result.append(Int(sqlite3_column_int64(statement, 0)))
        }
    }

    func metadataNeeds(_ id: UUID) throws -> MetadataNeeds {
        try open(id)
        try Storage.require(0, free: Storage.available())
        try sql("BEGIN IMMEDIATE")
        do {
            try buildKeys()
            try sql("COMMIT")
        } catch {
            try? sql("ROLLBACK")
            throw error
        }
        let query = try prepare("""
            SELECT EXISTS(SELECT 1 FROM links l WHERE k < 'z:' AND NOT EXISTS
                (SELECT 1 FROM titles t WHERE t.k=l.k)),
                EXISTS(SELECT 1 FROM links l WHERE k >= 'z:' AND NOT EXISTS
                (SELECT 1 FROM maps m WHERE m.k=l.k)),
                EXISTS(SELECT 1 FROM links l WHERE k >= 'z:' AND NOT EXISTS
                (SELECT 1 FROM titles t WHERE t.k=l.k)), (SELECT count(*) FROM sources)
            """)
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW else { throw IndexError("Could not inspect index.") }
        let sources = Int(sqlite3_column_int64(query, 3))
        let saved = try prepare("SELECT part FROM imported WHERE sources=?")
        defer { sqlite3_finalize(saved) }
        try check(sqlite3_bind_int64(saved, 1, Int64(sources)))
        var completed = Set<String>()
        while true {
            let result = sqlite3_step(saved)
            if result != SQLITE_ROW { try check(result); break }
            completed.insert(String(cString: sqlite3_column_text(saved, 0)))
        }
        return MetadataNeeds(records: sqlite3_column_int(query, 0) != 0,
            map: sqlite3_column_int(query, 1) != 0, zTitles: sqlite3_column_int(query, 2) != 0,
            sources: sources, completed: completed)
    }

    func importTitles(_ id: UUID, url: URL, part: String? = nil, progress: @Sendable (Int) -> Void) throws -> String {
        try open(id)
        try Storage.require(0, free: Storage.available())
        try sql("BEGIN IMMEDIATE")
        do {
            try buildKeys()
            let match = try prepare("SELECT 1 FROM links WHERE k=? LIMIT 1")
            defer { sqlite3_finalize(match) }
            let book = try prepare("""
                INSERT INTO titles VALUES(?,?,?,?,0)
                ON CONFLICT(k) DO UPDATE SET info=excluded.info, terms=excluded.terms,
                conflict=(titles.conflict OR titles.digest!=excluded.digest)
                """)
            defer { sqlite3_finalize(book) }
            let map = try prepare("""
                INSERT INTO maps VALUES(?,?,?,0)
                ON CONFLICT(k) DO UPDATE SET conflict=(maps.conflict OR maps.digest!=excluded.digest OR maps.name!=excluded.name)
                """)
            defer { sqlite3_finalize(map) }
            var rows = 0, accepted = 0, recognized = 0
            try Bibliography.read(url) { row in
                rows += 1
                if rows % 2000 == 0 {
                    try Task.checkCancellation()
                    try Storage.require(0, free: Storage.available())
                    progress(rows)
                }
                guard let record = Bibliography.record(row) else { return }
                recognized += 1
                try check(sqlite3_bind_text(match, 1, record.key, -1, transient))
                let found = sqlite3_step(match)
                try check(sqlite3_reset(match))
                guard found == SQLITE_ROW else { try check(found); return }
                let stmt = record.citation == nil ? map : book
                try check(sqlite3_bind_text(stmt, 1, record.key, -1, transient))
                try check(sqlite3_bind_text(stmt, 2, record.hash, -1, transient))
                if let citation = record.citation {
                    let json = String(decoding: try JSONEncoder().encode(citation), as: UTF8.self)
                    let terms = (citation.title + " " + citation.summary).lowercased()
                    try check(sqlite3_bind_text(stmt, 3, json, -1, transient))
                    try check(sqlite3_bind_text(stmt, 4, terms, -1, transient))
                } else {
                    try check(sqlite3_bind_text(stmt, 3, record.filename, -1, transient))
                }
                try check(sqlite3_step(stmt))
                try check(sqlite3_reset(stmt))
                accepted += 1
            }
            guard recognized > 0 else { throw IndexError("No supported book records or file mappings found.") }
            try Task.checkCancellation()
            let count = try prepare("SELECT count(*) FROM resolved")
            defer { sqlite3_finalize(count) }
            guard sqlite3_step(count) == SQLITE_ROW else { throw IndexError("Could not count matches.") }
            let total = sqlite3_column_int64(count, 0)
            try check(sqlite3_reset(count))
            if let part {
                let save = try prepare("INSERT OR REPLACE INTO imported VALUES(?,(SELECT count(*) FROM sources))")
                defer { sqlite3_finalize(save) }
                try check(sqlite3_bind_text(save, 1, part, -1, transient))
                try check(sqlite3_step(save))
            }
            try sql("COMMIT")
            return "\(rows) rows read · \(accepted) relevant records · \(total) files with titles in this index."
        } catch {
            try? sql("ROLLBACK")
            throw error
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
