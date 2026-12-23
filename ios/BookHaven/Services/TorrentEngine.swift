import Foundation
import CryptoKit
import Network

enum TorrentEngineError: LocalizedError {
    case missingTorrentURL
    case invalidMetainfo
    case multiFileNotSupported
    case noHTTPTracker
    case trackerFailed
    case noPeers
    case peerProtocol
    case encryptedPeerUnsupported

    var errorDescription: String? {
        switch self {
        case .missingTorrentURL: "This record needs a direct .torrent URL to download."
        case .invalidMetainfo: "The torrent metainfo is invalid or missing its info dictionary."
        case .multiFileNotSupported: "Multi-file torrents are not supported by this iOS engine yet."
        case .noHTTPTracker: "This torrent does not advertise an HTTP tracker."
        case .trackerFailed: "The tracker did not return a usable peer list."
        case .noPeers: "The tracker returned no peers."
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

    mutating func parse() throws -> BValue {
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
        guard length >= 0, index + length <= data.count else { throw TorrentEngineError.invalidMetainfo }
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
            values[key] = try parse()
        }
        guard index < data.count else { throw TorrentEngineError.invalidMetainfo }
        index += 1
        return .dictionary(values)
    }
}

private struct TorrentFile {
    let path: [String]
    let length: Int64
    let offset: Int64
}

private struct TorrentMetainfo {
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
                      case .integer(let length) = file[Data("length".utf8)], length > 0,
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
        guard pieceLength > 0 else { throw TorrentEngineError.invalidMetainfo }
        self.files = files
        self.name = String(decoding: nameData, as: UTF8.self)
        self.pieceLength = Int(pieceLength)
        self.pieces = stride(from: 0, to: piecesData.count, by: 20).map { Data(piecesData[$0..<$0 + 20]) }
        self.infoHash = Data(Insecure.SHA1.hash(data: Self.infoBytes(data: data)))
        var trackers: [URL] = []
        if case .bytes(let announceData) = root[Data("announce".utf8)], let url = URL(string: String(decoding: announceData, as: UTF8.self)) { trackers.append(url) }
        if case .list(let tiers) = root[Data("announce-list".utf8)] {
            for tier in tiers {
                if case .list(let urls) = tier { for value in urls { if case .bytes(let bytes) = value, let url = URL(string: String(decoding: bytes, as: UTF8.self)) { trackers.append(url) } } }
            }
        }
        self.announce = trackers
    }

    private static func infoBytes(data: Data) -> Data {
        // The parser's dictionary does not retain byte ranges; re-encode the info dictionary canonically.
        // Standard torrent dictionaries are already sorted, and this preserves the usual info hash for manifests produced by compliant tools.
        var parser = BencodeParser(data: data)
        guard let parsed = try? parser.parse(), case .dictionary(let root) = parsed, let info = root[Data("info".utf8)] else { return Data() }
        return BencodeWriter.encode(info)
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

private struct PeerAddress { let host: String; let port: UInt16 }

final class TorrentTransferEngine {
    func download(torrentURL: URL, destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let metainfoData: Data
        if torrentURL.scheme?.lowercased() == "magnet" {
            metainfoData = try await MagnetMetadataFetcher().fetch(magnet: torrentURL)
        } else {
            (metainfoData, _) = try await URLSession.shared.data(from: torrentURL)
        }
        let torrent = try TorrentMetainfo(data: metainfoData)
        guard !torrent.announce.isEmpty else { throw TorrentEngineError.noHTTPTracker }
        var peers: [PeerAddress] = []
        for tracker in torrent.announce {
            do {
                if tracker.scheme?.lowercased() == "udp" { peers += try await UDPTrackerClient.announce(tracker: tracker, infoHash: torrent.infoHash, left: torrent.length) }
                else if tracker.scheme?.lowercased() == "http" || tracker.scheme?.lowercased() == "https" { peers += try await HTTPTrackerClient.announce(tracker: tracker, infoHash: torrent.infoHash, left: torrent.length) }
            } catch { continue }
        }
        guard !peers.isEmpty else { throw TorrentEngineError.noPeers }
        var lastError: Error = TorrentEngineError.peerProtocol
        for peer in peers.prefix(8) {
            do {
                let connection = try await PeerConnection(address: peer)
                defer { connection.cancel() }
                try await connection.handshake(infoHash: torrent.infoHash, extensions: true)
                try await connection.download(torrent: torrent, destination: destination, progress: progress)
                return
            } catch { lastError = error }
        }
        throw lastError
    }

}

private final class MagnetMetadataFetcher {
    func fetch(magnet: URL) async throws -> Data {
        guard let components = URLComponents(url: magnet, resolvingAgainstBaseURL: false),
              let xt = components.queryItems?.first(where: { $0.name == "xt" })?.value,
              let hashText = xt.split(separator: ":").last,
              let infoHash = Data(hex: String(hashText)), infoHash.count == 20 else { throw TorrentEngineError.invalidMetainfo }
        let trackers = (components.queryItems ?? []).filter { $0.name == "tr" }.compactMap { $0.value }.compactMap(URL.init(string:))
        for tracker in trackers {
            let peers: [PeerAddress]?
            if tracker.scheme?.lowercased() == "udp" {
                peers = try? await UDPTrackerClient.announce(tracker: tracker, infoHash: infoHash, left: 0)
            } else if tracker.scheme?.lowercased() == "http" || tracker.scheme?.lowercased() == "https" {
                peers = try? await HTTPTrackerClient.announce(tracker: tracker, infoHash: infoHash, left: 0)
            } else {
                peers = nil
            }
            for peer in (peers ?? []).prefix(8) {
                do {
                    let connection = try await PeerConnection(address: peer)
                    defer { connection.cancel() }
                    try await connection.handshake(infoHash: infoHash, extensions: true)
                    let info = try await connection.fetchMetadata()
                    let root: BValue = .dictionary([Data("info".utf8): info, Data("announce".utf8): .bytes(Data(tracker.absoluteString.utf8))])
                    return BencodeWriter.encode(root)
                } catch { continue }
            }
        }
        throw TorrentEngineError.noPeers
    }
}

private enum HTTPTrackerClient {
    static func announce(tracker: URL, infoHash: Data, left: Int64) async throws -> [PeerAddress] {
        guard var components = URLComponents(url: tracker, resolvingAgainstBaseURL: false) else { throw TorrentEngineError.trackerFailed }
        let peerID = Data("-BH0001-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))".utf8)
        let query = "info_hash=\(infoHash.percentEncoded)&peer_id=\(peerID.percentEncoded)&port=6881&uploaded=0&downloaded=0&left=\(left)&compact=1"
        components.percentEncodedQuery = [components.percentEncodedQuery, query].compactMap { $0 }.joined(separator: "&")
        let (data, _) = try await URLSession.shared.data(from: components.url!)
        var parser = BencodeParser(data: data)
        guard let parsed = try? parser.parse(), case .dictionary(let root) = parsed, case .bytes(let compact) = root[Data("peers".utf8)] else { throw TorrentEngineError.trackerFailed }
        guard compact.count >= 6 else { return [] }
        return stride(from: 0, to: compact.count - 5, by: 6).map { offset in
            let bytes = Array(compact[offset..<(offset + 6)])
            return PeerAddress(host: bytes[0...3].map(String.init).joined(separator: "."), port: UInt16(bytes[4]) << 8 | UInt16(bytes[5]))
        }
    }
}

private enum UDPTrackerClient {
    static func announce(tracker: URL, infoHash: Data, left: Int64) async throws -> [PeerAddress] {
        guard let host = tracker.host, let portValue = tracker.port, let port = NWEndpoint.Port(rawValue: UInt16(portValue)) else { throw TorrentEngineError.trackerFailed }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .udp)
        let queue = DispatchQueue(label: "BookHaven.UDPTracker")
        connection.start(queue: queue)
        defer { connection.cancel() }
        let transaction = UInt32.random(in: 1...UInt32.max)
        let connect = uint64(0x41727101980) + uint32(0) + uint32(transaction)
        let response = try await exchange(connection: connection, data: connect, queue: queue)
        guard response.count >= 16, uint32(response, at: 0) == 0, uint32(response, at: 4) == transaction else { throw TorrentEngineError.trackerFailed }
        let peerID = Data("-BH0001-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))".utf8)
        var announce = Data()
        announce.append(response.subdata(in: 8..<16))
        announce.append(uint32(1) + uint32(transaction))
        announce.append(infoHash)
        announce.append(peerID)
        announce.append(uint64(0) + uint64(UInt64(max(0, left))) + uint64(0) + uint32(0) + uint32(0) + uint32(UInt32.max) + uint16(6881))
        let result = try await exchange(connection: connection, data: announce, queue: queue)
        guard result.count >= 20, uint32(result, at: 0) == 1, uint32(result, at: 4) == transaction else { throw TorrentEngineError.trackerFailed }
        let compact = result.dropFirst(20)
        guard compact.count >= 6 else { return [] }
        return stride(from: 0, to: compact.count - 5, by: 6).map { offset in
            let bytes = Array(compact[offset..<(offset + 6)])
            return PeerAddress(host: bytes[0...3].map(String.init).joined(separator: "."), port: UInt16(bytes[4]) << 8 | UInt16(bytes[5]))
        }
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

    fileprivate static func uint16(_ value: UInt16) -> Data { Data([UInt8(value >> 8), UInt8(value)]) }
    fileprivate static func uint32(_ value: UInt32) -> Data { Data([UInt8(value >> 24), UInt8(value >> 16), UInt8(value >> 8), UInt8(value)]) }
    fileprivate static func uint64(_ value: UInt64) -> Data { uint32(UInt32(value >> 32)) + uint32(UInt32(value)) }
    fileprivate static func uint32(_ data: Data, at offset: Int) -> UInt32 { UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3]) }
}

private func +(lhs: Data, rhs: UInt32) -> Data { lhs + UDPTrackerClient.uint32(rhs) }
private func +(lhs: Data, rhs: UInt64) -> Data { lhs + UDPTrackerClient.uint64(rhs) }
private func +(lhs: Data, rhs: UInt16) -> Data { lhs + UDPTrackerClient.uint16(rhs) }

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

    init(address: PeerAddress) async throws {
        guard let port = NWEndpoint.Port(rawValue: address.port) else { throw TorrentEngineError.peerProtocol }
        connection = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: .tcp)
        try await withCheckedThrowingContinuation { continuation in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.resume()
                case .failed(let error): continuation.resume(throwing: error)
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func cancel() { connection.cancel() }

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
                if case .dictionary(let mappings) = dictionary[Data("m".utf8)], case .integer(let id) = mappings[Data("ut_metadata".utf8)] { extensionID = UInt8(id) }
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
                guard message.id == 20, message.payload.count > 1, message.payload[0] == extensionID else { continue }
                var parser = BencodeParser(data: Data(message.payload.dropFirst()))
                guard case .dictionary(let dictionary) = try parser.parse(), case .integer(let returnedPiece) = dictionary[Data("piece".utf8)], returnedPiece == piece else { continue }
                metadata.append(message.payload.dropFirst(1 + parser.index))
                received = true
            }
        }
        guard metadata.count == metadataSize else { throw TorrentEngineError.invalidMetainfo }
        var parser = BencodeParser(data: metadata)
        return try parser.parse()
    }

    func download(torrent: TorrentMetainfo, destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        var bitfield = Data()
        while bitfield.isEmpty {
            let message = try await receiveMessage()
            if message.id == 5 { bitfield = message.payload }
            if message.id == 0 { try await send(Data([1])) }
        }
        try await send(Data([0, 0, 0, 5, 2]))
        let handles = try openFiles(torrent: torrent, destination: destination)
        defer { handles.values.forEach { try? $0.close() } }
        for index in torrent.pieces.indices {
            let offset = index * torrent.pieceLength
            let length = min(torrent.pieceLength, Int(torrent.length) - offset)
            var piece = Data()
            var blockOffset = 0
            while blockOffset < length {
                let blockLength = min(16 * 1024, length - blockOffset)
                try await send(request(index: index, offset: blockOffset, length: blockLength))
                let message = try await receiveMessage()
                guard message.id == 7, message.payload.count >= 8 else { throw TorrentEngineError.peerProtocol }
                let receivedOffset = Int(message.payload[4]) << 24 | Int(message.payload[5]) << 16 | Int(message.payload[6]) << 8 | Int(message.payload[7])
                guard receivedOffset == blockOffset else { throw TorrentEngineError.peerProtocol }
                piece.append(message.payload.dropFirst(8))
                blockOffset += message.payload.count - 8
            }
            guard Data(Insecure.SHA1.hash(data: piece)) == torrent.pieces[index] else { throw TorrentEngineError.peerProtocol }
            try write(piece: piece, at: Int64(offset), torrent: torrent, handles: handles)
            progress(Double(offset + length) / Double(torrent.length))
        }
    }

    private func openFiles(torrent: TorrentMetainfo, destination: URL) throws -> [String: FileHandle] {
        let root = torrent.files.count == 1 ? destination.deletingLastPathComponent() : destination.appendingPathComponent(torrent.name, isDirectory: true)
        var handles: [String: FileHandle] = [:]
        for file in torrent.files {
            let safeParts = file.path.filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            guard safeParts.count == file.path.count, let last = safeParts.last else { throw TorrentEngineError.invalidMetainfo }
            let url = safeParts.dropLast().reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }.appendingPathComponent(last)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(file.length))
            handles[file.path.joined(separator: "/")] = handle
        }
        return handles
    }

    private func write(piece: Data, at offset: Int64, torrent: TorrentMetainfo, handles: [String: FileHandle]) throws {
        var cursor = offset
        var consumed = 0
        while consumed < piece.count {
            guard let file = torrent.files.first(where: { cursor >= $0.offset && cursor < $0.offset + $0.length }) else { throw TorrentEngineError.invalidMetainfo }
            let localOffset = cursor - file.offset
            let count = min(piece.count - consumed, Int(file.length - localOffset))
            guard let handle = handles[file.path.joined(separator: "/")] else { throw TorrentEngineError.invalidMetainfo }
            try handle.seek(toOffset: UInt64(localOffset))
            try handle.write(contentsOf: piece.subdata(in: consumed..<(consumed + count)))
            consumed += count
            cursor += Int64(count)
        }
    }

    private func request(index: Int, offset: Int, length: Int) -> Data {
        var payload = Data([0, 0, 0, 13, 6])
        [index, offset, length].forEach { value in payload.append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16), UInt8(value >> 8), UInt8(value)]) }
        return payload
    }

    private func sendMessage(id: UInt8, payload: Data) async throws {
        let body = Data([id]) + payload
        let length = body.count
        let header = Data([UInt8(length >> 24), UInt8(length >> 16), UInt8(length >> 8), UInt8(length)])
        try await send(header + body)
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func receive(count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: count - result.count) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) } else if let data { continuation.resume(returning: data) } else { continuation.resume(throwing: TorrentEngineError.peerProtocol) }
                }
            }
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
