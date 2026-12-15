#if canImport(Network)
import Foundation
import Network

/// A tiny HTTP/1.1 server on 127.0.0.1 that serves torrent files with byte-range
/// support, so AVPlayer and VLC can stream them while they download.
/// URLs look like http://127.0.0.1:<port>/stream/<infohash>/<file-index>/<name>.
public final class StreamServer: @unchecked Sendable {
    let queue = DispatchQueue(label: "latto.http", qos: .userInitiated)
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var startWaiters: [CheckedContinuation<UInt16, Error>] = []
    private var connections: [ObjectIdentifier: HTTPStreamConnection] = [:]
    var resolve: (String) -> TorrentSession? = { _ in nil }

    public init() {}

    public func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            queue.async {
                if self.port != 0 { cont.resume(returning: self.port); return }
                self.startWaiters.append(cont)
                if self.listener == nil { self.startListener() }
            }
        }
    }

    private func startListener() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.allowLocalEndpointReuse = true
        let l: NWListener
        do {
            l = try NWListener(using: params)
        } catch {
            finishStart(.failure(error))
            return
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            let c = HTTPStreamConnection(connection: conn, server: self)
            self.connections[ObjectIdentifier(c)] = c
            c.start()
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.port = l?.port?.rawValue ?? 0
                self.finishStart(.success(self.port))
            case .failed(let e):
                self.listener?.cancel()
                self.listener = nil
                self.port = 0
                self.finishStart(.failure(e))
            case .cancelled:
                self.listener = nil
                self.port = 0
            default:
                break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    private func finishStart(_ result: Result<UInt16, Error>) {
        let waiting = startWaiters
        startWaiters.removeAll()
        for w in waiting { w.resume(with: result) }
    }

    func connectionFinished(_ c: HTTPStreamConnection) {
        queue.async { self.connections[ObjectIdentifier(c)] = nil }
    }

    public static func path(infoHash: String, file: TorrentFile) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#;")
        let name = file.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "file"
        return "/stream/\(infoHash)/\(file.index)/\(name)"
    }
}

final class HTTPStreamConnection {
    private let connection: NWConnection
    private weak var server: StreamServer?
    private var buffer = Data()
    private var task: Task<Void, Never>?
    private var finished = false

    init(connection: NWConnection, server: StreamServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        guard let server else { return }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        connection.start(queue: server.queue)
        readHead()
    }

    private func readHead() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data { self.buffer.append(data) }
            if let end = HTTPRequestHead.headEnd(in: self.buffer) {
                guard let head = HTTPRequestHead.parse(self.buffer.prefix(end)) else { self.respondError(400); return }
                self.watchForClose()
                self.handle(head)
            } else if isComplete || error != nil || self.buffer.count > 64 * 1024 {
                self.finish()
            } else {
                self.readHead()
            }
        }
    }

    /// The client closing its side cancels the pump, so a stale reader stops steering downloads.
    private func watchForClose() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, isComplete, error in
            guard let self, !self.finished else { return }
            if isComplete || error != nil { self.finish() } else { self.watchForClose() }
        }
    }

    private func handle(_ head: HTTPRequestHead) {
        let parts = head.path.split(separator: "?").first.map { $0.split(separator: "/").map(String.init) } ?? []
        guard head.method == "GET" || head.method == "HEAD" else { respondError(405); return }
        guard parts.count >= 3, parts[0] == "stream", let fileIndex = Int(parts[2]),
              let session = server?.resolve(parts[1].lowercased()) else { respondError(404); return }
        guard let info = session.currentInfo, fileIndex < info.files.count else { respondError(503); return }
        let file = info.files[fileIndex]
        let length = file.length
        let rangeHeader = head.headers["range"]
        let range = ByteRangeParser.parse(rangeHeader, length: length)
        if rangeHeader != nil && range == nil {
            sendHeader(status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(length)", "Content-Length": "0"]) { [weak self] in self?.finish() }
            return
        }
        let start = range?.lowerBound ?? 0
        let end = range?.upperBound ?? max(0, length - 1)
        var headers: [String: String] = [
            "Content-Type": MediaKind.mimeType(fileName: file.name),
            "Accept-Ranges": "bytes",
            "Content-Length": "\(length == 0 ? 0 : end - start + 1)",
            "Cache-Control": "no-store",
        ]
        if range != nil { headers["Content-Range"] = "bytes \(start)-\(end)/\(length)" }
        let status = range != nil ? "206 Partial Content" : "200 OK"
        let isHead = head.method == "HEAD"
        sendHeader(status: status, headers: headers) { [weak self] in
            guard let self else { return }
            if isHead || length == 0 { self.finish(); return }
            self.task = Task { [weak self] in
                await self?.pump(session: session, file: fileIndex, from: start, through: end)
            }
        }
    }

    private func pump(session: TorrentSession, file: Int, from start: Int64, through end: Int64) async {
        let reader = session.openReader(file: file, offset: start)
        defer { session.closeReader(reader) }
        var position = start
        while position <= end && !Task.isCancelled {
            session.updateReader(reader, file: file, offset: position)
            let want = Int(min(Int64(512 * 1024), end - position + 1))
            do {
                let data = try await session.read(file: file, offset: position, maxLength: want)
                if data.isEmpty { break }
                try await send(data)
                position += Int64(data.count)
            } catch {
                break
            }
        }
        server?.queue.async { [weak self] in self?.finish() }
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private func sendHeader(status: String, headers: [String: String], then: @escaping () -> Void) {
        var text = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers { text += "\(k): \(v)\r\n" }
        text += "Connection: close\r\n\r\n"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil { self?.finish() } else { then() }
        })
    }

    private func respondError(_ code: Int) {
        let reason = [400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed", 503: "Service Unavailable"][code] ?? "Error"
        sendHeader(status: "\(code) \(reason)", headers: ["Content-Length": "0"]) { [weak self] in self?.finish() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        task?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.connectionFinished(self)
    }
}
#endif
