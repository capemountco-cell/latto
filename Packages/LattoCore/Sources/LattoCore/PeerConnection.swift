#if canImport(Network)
import Foundation
import Network

/// One TCP connection to a peer, driven entirely on the session's queue.
final class PeerConnection {
    let id: Int
    let address: PeerAddress
    private let connection: NWConnection
    weak var session: TorrentSession?

    private var framer = MessageFramer()
    private(set) var handshaken = false
    private(set) var closed = false
    var supportsExtensions = false
    var extensionIds: [String: UInt8] = [:]
    var client: String?
    var peerChoking = true
    var amInterested = false
    var bitfield: Bitfield?
    var rawBitfield: Data?
    var pendingHaves: [Int] = []
    var haveAll = false
    /// Outstanding block requests, keyed piece << 32 | begin.
    var pending = Set<Int64>()
    var maxPipeline = 48
    let createdAt: Double
    var lastDataAt: Double
    var bytesReceived: Int64 = 0

    init?(id: Int, address: PeerAddress, session: TorrentSession) {
        guard let port = NWEndpoint.Port(rawValue: address.port), address.port > 0 else { return nil }
        self.id = id
        self.address = address
        self.session = session
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 8
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        connection = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: params)
        createdAt = Date().timeIntervalSince1970
        lastDataAt = createdAt
    }

    func start(on queue: DispatchQueue, handshake: Data) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendRaw(handshake)
                self.receive()
            case .failed, .cancelled:
                self.close()
            case .waiting:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.lastDataAt = Date().timeIntervalSince1970
                self.bytesReceived += Int64(data.count)
                self.framer.append(data)
                self.process()
            }
            if isComplete || error != nil {
                self.close()
            } else if !self.closed {
                self.receive()
            }
        }
    }

    private func process() {
        if !handshaken {
            guard let raw = framer.take(Handshake.length) else { return }
            guard let hs = try? Handshake.parse(raw), hs.infoHash == session?.infoHash else {
                close()
                return
            }
            handshaken = true
            supportsExtensions = hs.supportsExtensions
            session?.peerDidHandshake(self)
        }
        do {
            while !closed, let message = try framer.next() {
                session?.handle(message, from: self)
            }
        } catch {
            close()
        }
    }

    func send(_ message: PeerMessage) { sendRaw(message.encoded()) }

    func sendRaw(_ data: Data) {
        guard !closed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
        })
    }

    func has(_ piece: Int) -> Bool { haveAll || (bitfield?[piece] ?? false) }

    func close() {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        session?.peerDidClose(self)
    }

    static func key(piece: Int, begin: Int) -> Int64 { Int64(piece) << 32 | Int64(begin) }
}
#endif
