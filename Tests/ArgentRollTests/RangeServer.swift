import Foundation
import Network

/// A web server on this Mac for one suite: it serves what it is given, by name, over HTTP/1.1 on the loopback address, with
/// byte ranges, an `ETag` and `Accept-Ranges` as a release's storage serves an asset, so `URLSession` can take a download that
/// was cut up again. `cut` ends the next answer for a name after so many bytes of its body by closing the connection, as a
/// network that drops does.
final class RangeServer: @unchecked Sendable {
    /// One `GET` it answered: the name asked for, and the byte the answer began at.
    struct Request: Equatable, Sendable {
        var name: String
        var from: Int
    }

    struct NotListening: Error {}

    private let listener: NWListener
    private let queue = DispatchQueue(label: "argent.tests.range-server")
    private let lock = NSLock()
    private var files: [String: Data]
    private var cuts: [String: Int] = [:]
    private var asked: [Request] = []

    init(files: [String: Data]) throws {
        self.files = files
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        ready.wait()
        guard listener.port != nil else { throw NotListening() }
    }

    deinit { listener.cancel() }

    var port: UInt16 { listener.port?.rawValue ?? 0 }

    func url(_ name: String) -> URL { URL(string: "http://127.0.0.1:\(port)/\(name)")! }

    /// The next answer for `name` ends after `bytes` of its body, once.
    func cut(_ name: String, after bytes: Int) {
        lock.withLock { cuts[name] = bytes }
    }

    /// What `name` is from now on, or that it is not there.
    func set(_ name: String, to data: Data?) {
        lock.withLock { files[name] = data }
    }

    /// Every `GET` answered so far, in order.
    var requests: [Request] { lock.withLock { asked } }

    func stop() { listener.cancel() }

    // MARK: Answering

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            var head = soFar
            if let data { head.append(data) }
            guard let end = head.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { connection.cancel() } else { self.receive(connection, head) }
                return
            }
            self.answer(connection, String(decoding: head[..<end.lowerBound], as: UTF8.self))
        }
    }

    private func answer(_ connection: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count >= 2, first[0] == "GET" || first[0] == "HEAD" else {
            connection.cancel()
            return
        }
        let isGet = first[0] == "GET"
        let name = String(first[1].drop { $0 == "/" })
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let body = lock.withLock({ files[name] }) else {
            send(connection, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        let etag = "\"\(name)-\(body.count)\""
        var from = 0
        if let range = headers["range"], range.hasPrefix("bytes="), range.hasSuffix("-"), let start = Int(range.dropFirst(6).dropLast()),
           start < body.count, headers["if-range"].map({ $0 == etag }) ?? true {
            from = start
        }
        var cut: Int?
        if isGet {
            cut = lock.withLock {
                asked.append(Request(name: name, from: from))
                return cuts.removeValue(forKey: name)
            }
        }
        var response = "HTTP/1.1 \(from > 0 ? "206 Partial Content" : "200 OK")\r\nContent-Type: application/octet-stream\r\n"
            + "Accept-Ranges: bytes\r\nETag: \(etag)\r\nContent-Length: \(body.count - from)\r\nConnection: close\r\n"
        if from > 0 { response += "Content-Range: bytes \(from)-\(body.count - 1)/\(body.count)\r\n" }
        var payload = Data((response + "\r\n").utf8)
        if isGet {
            let rest = body[(body.startIndex + from)...]
            payload.append(cut.map { rest.prefix($0) } ?? rest)
        }
        send(connection, payload)
    }

    /// Sends and closes: with less than the length it promised, that is a download cut.
    private func send(_ connection: NWConnection, _ payload: Data) {
        connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
    }
}
