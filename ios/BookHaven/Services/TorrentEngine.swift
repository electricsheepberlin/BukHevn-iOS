import Foundation
import CryptoKit
import Network

enum TorrentEngineError: LocalizedError {
    case missingTorrentURL
    case invalidMetainfo
    case multiFileNotSupported
    case noHTTPTracker
    case trackerFailed
    case peerProtocol
    case encryptedPeerUnsupported

    var errorDescription: String? {
        switch self {
        case .missingTorrentURL: "This record needs a direct .torrent URL to download."
        case .invalidMetainfo: "The torrent metainfo is invalid or missing its info dictionary."
        case .multiFileNotSupported: "Multi-file torrents are not supported by this iOS engine yet."
        case .noHTTPTracker: "This torrent has no supported UDP or HTTP tracker."
        case .trackerFailed: "The tracker did not return a usable peer list."
        case .peerProtocol: "The peer closed the connection or sent an invalid BitTorrent message."
        case .encryptedPeerUnsupported: "This peer requires MSE/PE protocol encryption, which is not enabled in this build."
        }
    }
}

private indirect enum BValue {
    case integer(Int64)
    case bytes(Data)
    case list([BValue])
    case dictionary([Data: BValue])
}

private struct BencodeParser {
    let data: Data
    var index = 0
    var depth = 0
    var infoRange: Range<Int>?

    mutating func parse() throws -> BValue {
        guard depth < 64 else { throw TorrentEngineError.invalidMetainfo }
        depth += 1
        defer { depth -= 1 }
        guard index < data.count else { throw TorrentEngineError.invalidMetainfo }
        switch data[index] {
        case 105: return try parseInteger()
        case 108: return try parseList()
        case 100: return try parseDictionary()
        case 48...57: return try parseBytes()
        default: throw TorrentEngineError.invalidMetainfo
        }
    }

    private mutating func parseInteger() throws -> BValue {
        index += 1
        let start = index
        while index < data.count, data[index] != 101 { index += 1 }
        guard index < data.count, let value = Int64(String(decoding: data[start..<index], as: UTF8.self)) else { throw TorrentEngineError.invalidMetainfo }
        index += 1
        return .integer(value)
    }

    private mutating func parseBytes() throws -> BValue {
        let start = index
        while index < data.count, data[index] != 58 { index += 1 }
        guard index < data.count, let length = Int(String(decoding: data[start..<index], as: UTF8.self)) else { throw TorrentEngineError.invalidMetainfo }
        index += 1
        guard length >= 0, length <= data.count - index else { throw TorrentEngineError.invalidMetainfo }
        let value = Data(data[index..<(index + length)])
        index += length
        return .bytes(value)
    }

    private mutating func parseList() throws -> BValue {
        index += 1
        var values: [BValue] = []
        while index < data.count, data[index] != 101 { values.append(try parse()) }
        guard index < data.count else { throw TorrentEngineError.invalidMetainfo }
        index += 1
        return .list(values)
    }

    private mutating func parseDictionary() throws -> BValue {
        index += 1
        var values: [Data: BValue] = [:]
        while index < data.count, data[index] != 101 {
            guard case .bytes(let key) = try parse() else { throw TorrentEngineError.invalidMetainfo }
            guard values[key] == nil else { throw TorrentEngineError.invalidMetainfo }
            let start = index
            values[key] = try parse()
            if depth == 1 && key == Data("info".utf8) { infoRange = start..<index }
        }
        guard index < data.count else { throw TorrentEngineError.invalidMetainfo }
        index += 1
        return .dictionary(values)
    }
}

struct TorrentFile {
    let path: [String]
    let length: Int64
    let offset: Int64
}

struct TorrentMetainfo {
    var hex: String { infoHash.map { String(format: "%02x", $0) }.joined() }
    let announce: [URL]
    let name: String
    let length: Int64
    let files: [TorrentFile]
    let pieceLength: Int
    let pieces: [Data]
    let infoHash: Data

    init(data: Data) throws {
        var parser = BencodeParser(data: data)
        guard case .dictionary(let root) = try parser.parse(),
              case .dictionary(let info) = root[Data("info".utf8)] else { throw TorrentEngineError.invalidMetainfo }
        guard case .bytes(let nameData) = info[Data("name".utf8)],
              case .integer(let pieceLength) = info[Data("piece length".utf8)],
              case .bytes(let piecesData) = info[Data("pieces".utf8)],
              piecesData.count % 20 == 0 else { throw TorrentEngineError.invalidMetainfo }
        let files: [TorrentFile]
        if case .list(let values) = info[Data("files".utf8)] {
            var offset: Int64 = 0
            files = try values.map { value in
                guard case .dictionary(let file) = value,
                      case .integer(let length) = file[Data("length".utf8)], length >= 0, length <= Int64.max - offset,
                      case .list(let pathValues) = file[Data("path".utf8)] else { throw TorrentEngineError.invalidMetainfo }
                let path = pathValues.compactMap { value -> String? in
                    guard case .bytes(let bytes) = value else { return nil }
                    return String(data: bytes, encoding: .utf8)
                }
                guard path.count == pathValues.count, !path.isEmpty else { throw TorrentEngineError.invalidMetainfo }
                defer { offset += length }
                return TorrentFile(path: path, length: length, offset: offset)
            }
            self.length = files.reduce(0) { $0 + $1.length }
        } else if case .integer(let singleLength) = info[Data("length".utf8)], singleLength > 0 {
            self.length = singleLength
            files = [TorrentFile(path: [String(decoding: nameData, as: UTF8.self)], length: singleLength, offset: 0)]
        } else {
            throw TorrentEngineError.invalidMetainfo
        }
        guard let range = parser.infoRange, parser.index == data.count, self.length > 0,
              pieceLength > 0, pieceLength <= 64 * 1024 * 1024,
              (self.length - 1) / pieceLength + 1 == Int64(piecesData.count / 20),
              files.allSatisfy({ $0.path.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.utf8.contains(0) } })
        else { throw TorrentEngineError.invalidMetainfo }
        self.files = files
        self.name = String(decoding: nameData, as: UTF8.self)
        self.pieceLength = Int(pieceLength)
        self.pieces = stride(from: 0, to: piecesData.count, by: 20).map { Data(piecesData[$0..<$0 + 20]) }
        self.infoHash = Data(Insecure.SHA1.hash(data: data[range]))
        var trackers: [URL] = []
        if case .bytes(let announceData) = root[Data("announce".utf8)], let url = URL(string: String(decoding: announceData, as: UTF8.self)) { trackers.append(url) }
        if case .list(let tiers) = root[Data("announce-list".utf8)] {
            for tier in tiers {
                if case .list(let urls) = tier { for value in urls { if case .bytes(let bytes) = value, let url = URL(string: String(decoding: bytes, as: UTF8.self)) { trackers.append(url) } } }
            }
        }
        self.announce = trackers
    }

}

private enum BencodeWriter {
    static func encode(_ value: BValue) -> Data {
        switch value {
        case .integer(let value): return Data("i\(value)e".utf8)
        case .bytes(let value): return Data("\(value.count):".utf8) + value
        case .list(let values): return Data("l".utf8) + values.reduce(into: Data()) { $0.append(encode($1)) } + Data("e".utf8)
        case .dictionary(let values):
            var result = Data("d".utf8)
            for key in values.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) { result.append(encode(.bytes(key))); result.append(encode(values[key]!)) }
            result.append(101)
            return result
        }
    }
}

struct PeerAddress: Hashable { let host: String; let port: UInt16 }

typealias TorrentStatus = @MainActor @Sendable (String) -> Void

struct TrackerReply {
    let seeders: Int64?
    let peers: [PeerAddress]

    init(seeders: Int64?, compact: Data) throws {
        guard compact.count.isMultiple(of: 6) else { throw TorrentEngineError.trackerFailed }
        self.seeders = seeders
        self.peers = stride(from: 0, to: compact.count, by: 6).compactMap { offset in
            let bytes = Array(compact[offset..<(offset + 6)])
            let port = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
            guard port != 0 else { return nil }
            return PeerAddress(host: bytes[0...3].map(String.init).joined(separator: "."), port: port)
        }
    }

    static func http(_ data: Data) throws -> TrackerReply {
        var parser = BencodeParser(data: data)
        guard let parsed = try? parser.parse(), case .dictionary(let root) = parsed else {
            throw TorrentEngineError.trackerFailed
        }
        if case .bytes(let reason) = root[Data("failure reason".utf8)] {
            throw IndexError("Tracker rejected request. " + String(decoding: reason.prefix(160), as: UTF8.self))
        }
        guard case .bytes(let compact) = root[Data("peers".utf8)] else {
            throw TorrentEngineError.trackerFailed
        }
        var seeds: Int64?
        if case .integer(let count) = root[Data("complete".utf8)], count >= 0 { seeds = count }
        return try TrackerReply(seeders: seeds, compact: compact)
    }

    static func udp(_ data: Data, transaction: UInt32) throws -> TrackerReply {
        guard data.count >= 20, UDPTrackerClient.uint32(data, at: 0) == 1,
              UDPTrackerClient.uint32(data, at: 4) == transaction else { throw TorrentEngineError.trackerFailed }
        return try TrackerReply(seeders: Int64(UDPTrackerClient.uint32(data, at: 16)),
                                compact: Data(data.dropFirst(20)))
    }
}

struct Swarm {
    private(set) var peers = [PeerAddress]()
    private var seen = Set<PeerAddress>()
    private(set) var seeds: Int64?
    var replies = 0
    var failures = 0

    mutating func add(_ reply: TrackerReply) {
        replies += 1
        if let value = reply.seeders { seeds = max(seeds ?? 0, value) }
        for peer in reply.peers where seen.insert(peer).inserted { peers.append(peer) }
    }

    var summary: String {
        let count = seeds.map { String($0) } ?? "unknown"
        let label = replies > 1 ? "Seeders (highest report)" : "Reported seeders"
        return "\(label) \(count) · \(peers.count) peers found\nTrackers \(replies) replied · \(failures) failed"
    }

    static func discover(_ urls: [URL], hash: Data, left: Int64, cellular: Bool,
                         status: TorrentStatus) async throws -> Swarm {
        var seen = Set<URL>()
        let trackers = urls.filter { ["udp","https","http"].contains($0.scheme?.lowercased() ?? "") && seen.insert($0).inserted }
        guard !trackers.isEmpty else { throw TorrentEngineError.noHTTPTracker }
        var swarm = Swarm()
        var failure = ""
        for (i, url) in trackers.enumerated() {
            try Task.checkCancellation()
            let host = url.host ?? "tracker"
            await status("\(swarm.summary)\nContacting \(host) (\(i + 1)/\(trackers.count))…")
            do {
                let reply: TrackerReply
                if url.scheme?.lowercased() == "udp" {
                    reply = try await UDPTrackerClient.announce(tracker: url, infoHash: hash, left: left, cellular: cellular)
                } else {
                    reply = try await HTTPTrackerClient.announce(tracker: url, infoHash: hash, left: left, cellular: cellular)
                }
                swarm.add(reply)
            } catch {
                try Task.checkCancellation()
                swarm.failures += 1
                failure = "\(host) • \(error.localizedDescription)"
            }
        }
        await status(swarm.summary)
        guard swarm.replies > 0 else { throw IndexError("No tracker replied successfully. \(failure)") }
        guard !swarm.peers.isEmpty else {
            throw IndexError("No usable IPv4 peers returned. " + failure)
        }
        return swarm
    }
}

final class TorrentTransferEngine {
    static func metadata(_ book: Book, cellular: Bool, status: TorrentStatus = { _ in }) async throws -> Data {
        var last: Error = TorrentEngineError.missingTorrentURL
        for url in [book.manifestURL, book.torrentURL].compactMap({ $0 }) {
            try Task.checkCancellation()
            do {
                let data: Data
                if url.scheme?.lowercased() == "magnet" {
                    data = try await MagnetMetadataFetcher().fetch(magnet: url, cellular: cellular, status: status)
                } else {
                    data = try await fetchHTTP(url, cellular: cellular)
                }
                let parsed = try TorrentMetainfo(data: data)
                guard book.infoHash == nil || book.infoHash?.lowercased() == parsed.hex else {
                    throw IndexError("Inventory hash mismatch.")
                }
                return data
            } catch { last = error }
        }
        throw last
    }

    func download(item: FileSelection, destination: URL, cellular: Bool = true, supplied: Data? = nil, status: @escaping TorrentStatus = { _ in }, progress: @escaping @Sendable (Double) -> Void) async throws {
        let metainfoData: Data
        if let supplied { metainfoData = supplied }
        else { metainfoData = try await FileIndex.shared.metadata(item) }
        let torrent = try TorrentMetainfo(data: metainfoData)
        guard torrent.hex == item.hash, torrent.files.indices.contains(item.position) else {
            throw TorrentEngineError.invalidMetainfo
        }
        let selected = torrent.files[item.position]
        guard selected.path.joined(separator: "/") == item.path, selected.length == item.size, item.size > 0 else {
            throw TorrentEngineError.invalidMetainfo
        }
        try Storage.require(item.size, free: Storage.available())
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let swarm = try await Swarm.discover(torrent.announce, hash: torrent.infoHash, left: torrent.length,
                                             cellular: cellular, status: status)
        var lastError: Error = TorrentEngineError.peerProtocol
        let candidates = swarm.peers.prefix(8)
        for (i, peer) in candidates.enumerated() {
            try Task.checkCancellation()
            let label = "Peer \(i + 1) of \(candidates.count)"
            await status("\(swarm.summary)\n\(label) • Connecting…" + (i == 0 ? "" : "\nPrevious attempt • \(lastError.localizedDescription)"))
            var attempt: PeerConnection?
            do {
                let connection = try PeerConnection(address: peer, cellular: cellular)
                attempt = connection
                defer { connection.cancel() }
                try await connection.handshake(infoHash: torrent.infoHash, extensions: false)
                await status("\(swarm.summary)\n\(label) connected • Waiting for upload permission…")
                try await connection.download(torrent: torrent, selected: selected, destination: destination,
                    phase: { phase in status("\(swarm.summary)\n\(label) • \(phase)") }, progress: progress)
                await status(swarm.summary)
                return
            } catch let error as IndexError { throw error }
            catch {
                if attempt?.timedOut == true { lastError = IndexError("Peer did not respond for 25 seconds.") }
                else { lastError = error }
            }
        }
        await status(swarm.summary)
        throw IndexError("All \(candidates.count) peer attempts failed. Last error • \(lastError.localizedDescription)")
    }

}

private final class MagnetMetadataFetcher {
    func fetch(magnet: URL, cellular: Bool, status: TorrentStatus) async throws -> Data {
        guard let components = URLComponents(url: magnet, resolvingAgainstBaseURL: false),
              let xt = components.queryItems?.first(where: { $0.name == "xt" })?.value,
              let hashText = xt.split(separator: ":").last,
              let infoHash = Data(hex: String(hashText)), infoHash.count == 20 else { throw TorrentEngineError.invalidMetainfo }
        let trackers = (components.queryItems ?? []).filter { $0.name == "tr" }.compactMap { $0.value }.compactMap(URL.init(string:))
        let swarm = try await Swarm.discover(trackers, hash: infoHash, left: 1, cellular: cellular, status: status)
        var last: Error = TorrentEngineError.peerProtocol
        for (i, peer) in swarm.peers.prefix(8).enumerated() {
            try Task.checkCancellation()
            await status("\(swarm.summary)\nRequesting metadata from peer \(i + 1)…")
            do {
                let connection = try PeerConnection(address: peer, cellular: cellular)
                defer { connection.cancel() }
                try await connection.handshake(infoHash: infoHash, extensions: true)
                let info = try await connection.fetchMetadata()
                guard Data(Insecure.SHA1.hash(data: BencodeWriter.encode(info))) == infoHash else {
                    throw TorrentEngineError.invalidMetainfo
                }
                let root: BValue = .dictionary([Data("info".utf8): info, Data("announce".utf8): .bytes(Data(trackers[0].absoluteString.utf8)),
                    Data("announce-list".utf8): .list(trackers.map { .list([.bytes(Data($0.absoluteString.utf8))]) })])
                return BencodeWriter.encode(root)
            } catch { last = error }
        }
        throw IndexError("\(swarm.summary)\nMetadata exchange failed. \(last.localizedDescription)")
    }
}

private enum HTTPTrackerClient {
    static func announce(tracker: URL, infoHash: Data, left: Int64, cellular: Bool = true) async throws -> TrackerReply {
        guard var components = URLComponents(url: tracker, resolvingAgainstBaseURL: false) else { throw TorrentEngineError.trackerFailed }
        let peerID = Data("-BH0001-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))".utf8)
        let query = "info_hash=\(infoHash.percentEncoded)&peer_id=\(peerID.percentEncoded)&port=6881&uploaded=0&downloaded=0&left=\(left)&compact=1"
        components.percentEncodedQuery = [components.percentEncodedQuery, query].compactMap { $0 }.joined(separator: "&")
        guard let url = components.url else { throw TorrentEngineError.trackerFailed }
        let data = try await fetchHTTP(url, cellular: cellular)
        return try TrackerReply.http(data)
    }
}

private enum UDPTrackerClient {
    static func announce(tracker: URL, infoHash: Data, left: Int64, cellular: Bool = true) async throws -> TrackerReply {
        guard let host = tracker.host, let portValue = tracker.port, let value = UInt16(exactly: portValue), let port = NWEndpoint.Port(rawValue: value) else { throw TorrentEngineError.trackerFailed }
        let params = NWParameters.udp
        if !cellular { params.prohibitedInterfaceTypes = [.cellular] }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        let deadline = ContinuousClock.now + .seconds(12)
        let timeout = Task { try await Task.sleep(until: deadline, clock: .continuous); connection.cancel() }
        defer { timeout.cancel() }
        let queue = DispatchQueue(label: "BookHaven.UDPTracker")
        connection.start(queue: queue)
        defer { connection.cancel() }
        let transaction = UInt32.random(in: 1...UInt32.max)
        let connect = uint64(0x41727101980) + uint32(0) + uint32(transaction)
        let response: Data
        do { response = try await exchange(connection: connection, data: connect, queue: queue) }
        catch {
            if ContinuousClock.now >= deadline { throw IndexError("UDP tracker timed out after 12 seconds.") }
            throw error
        }
        guard response.count >= 16, uint32(response, at: 0) == 0, uint32(response, at: 4) == transaction else { throw TorrentEngineError.trackerFailed }
        let peerID = Data("-BH0001-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))".utf8)
        var announce = Data()
        announce.append(response.subdata(in: 8..<16))
        announce.append(uint32(1) + uint32(transaction))
        announce.append(infoHash)
        announce.append(peerID)
        announce.append(uint64(0) + uint64(UInt64(max(0, left))) + uint64(0) + uint32(0) + uint32(0) + uint32(transaction) + uint32(UInt32.max) + uint16(6881))
        let result: Data
        do { result = try await exchange(connection: connection, data: announce, queue: queue) }
        catch {
            if ContinuousClock.now >= deadline { throw IndexError("UDP tracker timed out after 12 seconds.") }
            throw error
        }
        return try TrackerReply.udp(result, transaction: transaction)
    }

    private static func exchange(connection: NWConnection, data: Data, queue: DispatchQueue) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error); return }
                connection.receiveMessage { data, _, _, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: TorrentEngineError.trackerFailed) }
                }
            })
        }
    }

    fileprivate static func uint16(_ value: UInt16) -> Data { Data([UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]) }
    fileprivate static func uint32(_ value: UInt32) -> Data { Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]) }
    fileprivate static func uint64(_ value: UInt64) -> Data { uint32(UInt32(value >> 32)) + uint32(UInt32(truncatingIfNeeded: value)) }
    fileprivate static func uint32(_ data: Data, at offset: Int) -> UInt32 { UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3]) }
}


private extension Data {
    var percentEncoded: String { map { String(format: "%%%02X", $0) }.joined() }

    init?(hex: String) {
        guard hex.count == 40 else { return nil }
        var result = Data(capacity: 20)
        var cursor = hex.startIndex
        for _ in 0..<20 {
            let next = hex.index(cursor, offsetBy: 2)
            guard let byte = UInt8(hex[cursor..<next], radix: 16) else { return nil }
            result.append(byte)
            cursor = next
        }
        self = result
    }
}

private final class PeerConnection {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "BookHaven.TorrentPeer")

    private var timeout: DispatchWorkItem?
    private var deadline = ContinuousClock.now
    var timedOut: Bool { ContinuousClock.now >= deadline }

    init(address: PeerAddress, cellular: Bool = true) throws {
        guard let port = NWEndpoint.Port(rawValue: address.port) else { throw TorrentEngineError.peerProtocol }
        let parameters = NWParameters.tcp
        if !cellular { parameters.prohibitedInterfaceTypes = [.cellular] }
        connection = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: parameters)
        connection.start(queue: queue)
    }

    private func armTimeout() throws {
        try Task.checkCancellation()
        timeout?.cancel()
        deadline = ContinuousClock.now + .seconds(25)
        let work = DispatchWorkItem { [connection] in connection.cancel() }
        timeout = work
        queue.asyncAfter(deadline: .now() + 25, execute: work)
    }

    func cancel() { timeout?.cancel(); connection.cancel() }

    func handshake(infoHash: Data, extensions: Bool = false) async throws {
        let peerID = Data("-BH0001-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))".utf8)
        var reserved = Data(repeating: 0, count: 8)
        if extensions { reserved[5] = 0x10 }
        let message = Data([19]) + Data("BitTorrent protocol".utf8) + reserved + infoHash + peerID
        try await send(message)
        let response = try await receive(count: 68)
        guard response.count == 68 else { throw TorrentEngineError.peerProtocol }
        guard Data(response[28..<48]) == infoHash else { throw TorrentEngineError.peerProtocol }
    }

    func fetchMetadata() async throws -> BValue {
        let request = BencodeWriter.encode(.dictionary([Data("m".utf8): .dictionary([Data("ut_metadata".utf8): .integer(1)])]))
        try await sendMessage(id: 20, payload: Data([0]) + request)
        var extensionID: UInt8?
        var metadataSize = 0
        while extensionID == nil || metadataSize == 0 {
            let message = try await receiveMessage()
            guard message.id == 20, !message.payload.isEmpty else { continue }
            var parser = BencodeParser(data: Data(message.payload.dropFirst()))
            guard case .dictionary(let dictionary) = try parser.parse() else { continue }
            if message.payload[0] == 0 {
                if case .dictionary(let mappings) = dictionary[Data("m".utf8)], case .integer(let id) = mappings[Data("ut_metadata".utf8)] { guard id > 0, let valid = UInt8(exactly: id) else { throw TorrentEngineError.peerProtocol }; extensionID = valid }
                if case .integer(let size) = dictionary[Data("metadata_size".utf8)] { metadataSize = Int(size) }
            }
        }
        guard let extensionID, metadataSize > 0, metadataSize <= 64 * 1024 * 1024 else { throw TorrentEngineError.invalidMetainfo }
        let pieceCount = (metadataSize + 16_383) / 16_384
        var metadata = Data()
        for piece in 0..<pieceCount {
            let payload = BencodeWriter.encode(.dictionary([Data("msg_type".utf8): .integer(0), Data("piece".utf8): .integer(Int64(piece))]))
            try await sendMessage(id: 20, payload: Data([extensionID]) + payload)
            var received = false
            while !received {
                let message = try await receiveMessage()
                guard message.id == 20, message.payload.count > 1, message.payload[0] == 1 else { continue }
                var parser = BencodeParser(data: Data(message.payload.dropFirst()))
                guard case .dictionary(let dictionary) = try parser.parse(), case .integer(let returnedPiece) = dictionary[Data("piece".utf8)], returnedPiece == piece else { continue }
                guard case .integer(1) = dictionary[Data("msg_type".utf8)],
                      message.payload.count - 1 - parser.index == min(16384, metadataSize - metadata.count)
                else { throw TorrentEngineError.peerProtocol }
                metadata.append(message.payload.dropFirst(1 + parser.index))
                received = true
            }
        }
        guard metadata.count == metadataSize else { throw TorrentEngineError.invalidMetainfo }
        var parser = BencodeParser(data: metadata)
        return try parser.parse()
    }

    func download(torrent: TorrentMetainfo, selected: TorrentFile, destination: URL, phase: TorrentStatus, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await sendMessage(id: 2, payload: Data())
        while try await receiveMessage().id != 1 { try Task.checkCancellation() }
        await phase("Waiting for the first block…")
        var started = false
        let partial = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try Data().write(to: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        var written: Int64 = 0
        progress(0)
        var lastReport = ContinuousClock.now
        let plan = PiecePlan(start: Int(selected.offset), length: Int(selected.length), width: torrent.pieceLength)
        for index in plan.indices {
            let offset = index * torrent.pieceLength
            let length = min(torrent.pieceLength, Int(torrent.length) - offset)
            if index == plan.indices.lowerBound || index % max(1, 67108864 / torrent.pieceLength) == 0 {
                try Storage.require(selected.length - written, free: Storage.available())
            }
            let slice = plan.bytes(in: index, count: length)
            var received: Int64 = 0
            var piece = Data(count: length)
            var next = 0
            var outstanding = [Data: Range<Int>]()
            // Keep a bounded window of blocks in flight within the selected piece.
            while next < length || !outstanding.isEmpty {
                try Task.checkCancellation()
                var requests = Data()
                while outstanding.count < 16 && next < length {
                    let count = min(16384, length - next)
                    let packet = request(index: index, offset: next, length: count)
                    outstanding[Data(packet[5..<13])] = next..<(next + count)
                    requests.append(packet)
                    next += count
                }
                if !requests.isEmpty { try await send(requests) }
                let message = try await receiveMessage()
                if message.id == 0 { throw TorrentEngineError.peerProtocol }
                if message.id != 7 { continue }
                guard let range = outstanding.removeValue(forKey: Data(message.payload.prefix(8))),
                      message.payload.count == 8 + range.count else { throw TorrentEngineError.peerProtocol }
                if !started { started = true; await phase("Receiving data") }
                piece.replaceSubrange(range, with: message.payload.dropFirst(8))
                received += Int64(range.clamped(to: slice).count)
                let now = ContinuousClock.now
                if now - lastReport >= .milliseconds(350), written + received < selected.length {
                    progress(Double(written + received) / Double(selected.length))
                    lastReport = now
                }
            }
            guard Data(Insecure.SHA1.hash(data: piece)) == torrent.pieces[index] else { throw TorrentEngineError.peerProtocol }
            try Task.checkCancellation()
            try handle.write(contentsOf: piece[slice])
            written += Int64(slice.count)
            if written == selected.length { progress(1) }
        }
        guard written == selected.length else { throw TorrentEngineError.invalidMetainfo }
        try handle.close()
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    private func request(index: Int, offset: Int, length: Int) -> Data {
        var payload = Data([0, 0, 0, 13, 6])
        [index, offset, length].forEach { value in payload.append(contentsOf: [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]) }
        return payload
    }

    private func sendMessage(id: UInt8, payload: Data) async throws {
        let body = Data([id]) + payload
        let length = body.count
        let header = Data([UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16), UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)])
        try await send(header + body)
    }

    private func send(_ data: Data) async throws {
        try armTimeout()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func receive(count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            try armTimeout()
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: count - result.count) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) } else if let data { continuation.resume(returning: data) } else { continuation.resume(throwing: TorrentEngineError.peerProtocol) }
                }
            }
            guard !chunk.isEmpty else { throw TorrentEngineError.peerProtocol }
            result.append(chunk)
        }
        return result
    }

    private func receiveMessage() async throws -> (id: UInt8, payload: Data) {
        let header = try await receive(count: 4)
        let length = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
        if length == 0 { return (255, Data()) }
        guard length <= 1024 * 1024 else { throw TorrentEngineError.peerProtocol }
        let body = try await receive(count: length)
        guard !body.isEmpty else { throw TorrentEngineError.peerProtocol }
        return (body[0], Data(body.dropFirst()))
    }
}

private func fetchHTTP(_ url: URL, cellular: Bool) async throws -> Data {
    guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw TorrentEngineError.invalidMetainfo }
    var request = URLRequest(url: url, timeoutInterval: 30)
    request.allowsCellularAccess = cellular
    let (bytes, response) = try await URLSession.shared.bytes(for: request)
    let cap = 64 * 1024 * 1024
    guard let http = response as? HTTPURLResponse, http.statusCode == 200, response.expectedContentLength <= Int64(cap)
    else { throw TorrentEngineError.invalidMetainfo }
    var data = Data()
    for try await byte in bytes {
        guard data.count < cap else { throw TorrentEngineError.invalidMetainfo }
        data.append(byte)
    }
    return data
}
