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

    var errorDescription: String? {
        switch self {
        case .missingTorrentURL: "This record needs a direct .torrent URL to download."
        case .invalidMetainfo: "The torrent metainfo is invalid or missing its info dictionary."
        case .multiFileNotSupported: "Multi-file torrents are not supported by this iOS engine yet."
        case .noHTTPTracker: "This torrent does not advertise an HTTP tracker."
        case .trackerFailed: "The tracker did not return a usable peer list."
        case .noPeers: "The tracker returned no peers."
        case .peerProtocol: "The peer closed the connection or sent an invalid BitTorrent message."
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

private struct TorrentMetainfo {
    let announce: [URL]
    let name: String
    let length: Int64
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
        if info[Data("files".utf8)] != nil { throw TorrentEngineError.multiFileNotSupported }
        guard case .integer(let length) = info[Data("length".utf8)], length > 0, pieceLength > 0 else { throw TorrentEngineError.invalidMetainfo }
        self.name = String(decoding: nameData, as: UTF8.self)
        self.length = length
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
        let (metainfoData, _) = try await URLSession.shared.data(from: torrentURL)
        let torrent = try TorrentMetainfo(data: metainfoData)
        guard let tracker = torrent.announce.first(where: { $0.scheme?.lowercased() == "http" || $0.scheme?.lowercased() == "https" }) else { throw TorrentEngineError.noHTTPTracker }
        let peers = try await announce(tracker: tracker, torrent: torrent)
        guard let peer = peers.first else { throw TorrentEngineError.noPeers }
        let connection = try await PeerConnection(address: peer)
        defer { connection.cancel() }
        try await connection.handshake(infoHash: torrent.infoHash)
        try await connection.download(torrent: torrent, destination: destination, progress: progress)
    }

    private func announce(tracker: URL, torrent: TorrentMetainfo) async throws -> [PeerAddress] {
        guard var components = URLComponents(url: tracker, resolvingAgainstBaseURL: false) else { throw TorrentEngineError.trackerFailed }
        let peerID = Data("-BH0001-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))".utf8)
        let query = "info_hash=\(torrent.infoHash.percentEncoded)&peer_id=\(peerID.percentEncoded)&port=6881&uploaded=0&downloaded=0&left=\(torrent.length)&compact=1"
        components.percentEncodedQuery = [components.percentEncodedQuery, query].compactMap { $0 }.joined(separator: "&")
        let (data, _) = try await URLSession.shared.data(from: components.url!)
        var parser = BencodeParser(data: data)
        guard let parsed = try? parser.parse(), case .dictionary(let root) = parsed, case .bytes(let compact) = root[Data("peers".utf8)] else { throw TorrentEngineError.trackerFailed }
        guard compact.count >= 6 else { return [] }
        return stride(from: 0, to: compact.count - 5, by: 6).compactMap { offset in
            let bytes = Array(compact[offset..<(offset + 6)])
            return PeerAddress(host: bytes[0...3].map(String.init).joined(separator: "."), port: UInt16(bytes[4]) << 8 | UInt16(bytes[5]))
        }
    }
}

private extension Data {
    var percentEncoded: String { map { String(format: "%%%02X", $0) }.joined() }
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

    func handshake(infoHash: Data) async throws {
        let peerID = Data("-BH0001-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))".utf8)
        var message = Data([19]) + Data("BitTorrent protocol".utf8) + Data(repeating: 0, count: 8) + infoHash + peerID
        try await send(message)
        let response = try await receive(count: 68)
        guard response.count == 68, Data(response[28..<48]) == infoHash else { throw TorrentEngineError.peerProtocol }
    }

    func download(torrent: TorrentMetainfo, destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        var bitfield = Data()
        while bitfield.isEmpty {
            let message = try await receiveMessage()
            if message.id == 5 { bitfield = message.payload }
            if message.id == 0 { try await send(Data([1])) }
        }
        try await send(Data([0, 0, 0, 5, 2]))
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        try handle.truncate(atOffset: UInt64(torrent.length))
        defer { try? handle.close() }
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
            try handle.seek(toOffset: UInt64(offset)); try handle.write(contentsOf: piece)
            progress(Double(offset + length) / Double(torrent.length))
        }
    }

    private func request(index: Int, offset: Int, length: Int) -> Data {
        var payload = Data([0, 0, 0, 13, 6])
        [index, offset, length].forEach { value in payload.append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16), UInt8(value >> 8), UInt8(value)]) }
        return payload
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { continuation in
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
