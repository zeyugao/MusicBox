import Foundation
import Network

struct HTTPRequest: Sendable, Equatable {
    let method: String
    let target: String
    let version: String
    /// Header names are lowercased; repeated headers are joined with ", ".
    let headers: [String: String]
    let body: Data

    var path: String {
        String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    var wantsConnectionClose: Bool {
        let connection = header("connection")?.lowercased() ?? ""
        if version == "HTTP/1.0" {
            return !connection.contains("keep-alive")
        }
        return connection.contains("close")
    }
}

struct HTTPResponse: Sendable, Equatable {
    var status: Int
    var headers: [(String, String)]
    var body: Data

    init(status: Int, headers: [(String, String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func json(_ value: MCPJSON, status: Int = 200) -> HTTPResponse {
        HTTPResponse(
            status: status,
            headers: [("Content-Type", "application/json")],
            body: value.encoded()
        )
    }

    func header(_ name: String) -> String? {
        headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
    }

    func serialized(closeConnection: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(for: status))\r\n"
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: \(closeConnection ? "close" : "keep-alive")\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    static func == (lhs: HTTPResponse, rhs: HTTPResponse) -> Bool {
        lhs.status == rhs.status
            && lhs.body == rhs.body
            && lhs.headers.map { "\($0.0):\($0.1)" } == rhs.headers.map { "\($0.0):\($0.1)" }
    }

    static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Content Too Large"
        case 415: "Unsupported Media Type"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 505: "HTTP Version Not Supported"
        default: "Status \(status)"
        }
    }
}

enum HTTPRequestParser {
    enum Result: Equatable {
        case incomplete
        case request(HTTPRequest, consumedBytes: Int)
        case failure(status: Int)
    }

    static let maxHeaderBytes = 32 * 1024
    static let maxBodyBytes = 4 * 1024 * 1024

    private static let headerTerminator = Data("\r\n\r\n".utf8)
    private static let lineTerminator = Data("\r\n".utf8)

    static func parse(_ buffer: Data) -> Result {
        guard let terminator = buffer.range(of: headerTerminator) else {
            return buffer.count > maxHeaderBytes ? .failure(status: 431) : .incomplete
        }
        let headerLength = terminator.lowerBound - buffer.startIndex
        guard headerLength <= maxHeaderBytes else { return .failure(status: 431) }
        guard let headerText = String(data: buffer[buffer.startIndex..<terminator.lowerBound], encoding: .utf8)
        else { return .failure(status: 400) }

        var lines = headerText.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, !requestLine[0].isEmpty, !requestLine[1].isEmpty else {
            return .failure(status: 400)
        }
        let version = String(requestLine[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return .failure(status: 505) }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .failure(status: 400) }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty, !name.contains(" ") else { return .failure(status: 400) }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                headers[name] = "\(existing), \(value)"
            } else {
                headers[name] = value
            }
        }

        let bodyStart = terminator.upperBound
        let body: Data
        let consumedEnd: Int
        if let transferEncoding = headers["transfer-encoding"] {
            guard transferEncoding.lowercased() == "chunked" else { return .failure(status: 501) }
            switch decodeChunkedBody(buffer, from: bodyStart) {
            case .incomplete:
                return .incomplete
            case .failure(let status):
                return .failure(status: status)
            case .complete(let decoded, let end):
                body = decoded
                consumedEnd = end
            }
        } else if let lengthText = headers["content-length"] {
            guard let length = Int(lengthText), length >= 0 else { return .failure(status: 400) }
            guard length <= maxBodyBytes else { return .failure(status: 413) }
            guard buffer.endIndex - bodyStart >= length else { return .incomplete }
            body = Data(buffer[bodyStart..<(bodyStart + length)])
            consumedEnd = bodyStart + length
        } else {
            body = Data()
            consumedEnd = bodyStart
        }

        let request = HTTPRequest(
            method: String(requestLine[0]),
            target: String(requestLine[1]),
            version: version,
            headers: headers,
            body: body
        )
        return .request(request, consumedBytes: consumedEnd - buffer.startIndex)
    }

    private enum ChunkedResult {
        case incomplete
        case failure(Int)
        case complete(Data, end: Int)
    }

    private static func decodeChunkedBody(_ buffer: Data, from start: Int) -> ChunkedResult {
        var body = Data()
        var cursor = start
        while true {
            guard let lineEnd = buffer.range(of: lineTerminator, in: cursor..<buffer.endIndex) else {
                return buffer.endIndex - cursor > 1_024 ? .failure(400) : .incomplete
            }
            guard let sizeLine = String(data: buffer[cursor..<lineEnd.lowerBound], encoding: .ascii),
                let sizeText = sizeLine.split(separator: ";", maxSplits: 1).first,
                let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16),
                size >= 0
            else { return .failure(400) }
            cursor = lineEnd.upperBound

            if size == 0 {
                // Skip optional trailers until the terminating empty line.
                while true {
                    guard let trailerEnd = buffer.range(of: lineTerminator, in: cursor..<buffer.endIndex) else {
                        return .incomplete
                    }
                    let isEmptyLine = trailerEnd.lowerBound == cursor
                    cursor = trailerEnd.upperBound
                    if isEmptyLine {
                        return .complete(body, end: cursor)
                    }
                }
            }

            guard body.count + size <= maxBodyBytes else { return .failure(413) }
            guard buffer.endIndex - cursor >= size + 2 else { return .incomplete }
            body.append(buffer[cursor..<(cursor + size)])
            cursor += size
            guard buffer[cursor..<(cursor + 2)] == lineTerminator else { return .failure(400) }
            cursor += 2
        }
    }
}

/// A minimal HTTP/1.1 server bound to the loopback interface.
final class LocalHTTPServer: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)
    }

    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private let queue = DispatchQueue(label: "MusicBox.LocalHTTPServer")
    private let handler: Handler
    private let onStateChange: @Sendable (State) -> Void
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPServerConnection] = [:]

    init(handler: @escaping Handler, onStateChange: @escaping @Sendable (State) -> Void) {
        self.handler = handler
        self.onStateChange = onStateChange
    }

    deinit {
        listener?.cancel()
    }

    /// Starts listening on `port`, or on an ephemeral port when `port` is 0.
    func start(port: UInt16) {
        queue.async { [self] in
            stopLocked()
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            parameters.allowLocalEndpointReuse = true

            let endpointPort = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: port)
            let listener: NWListener
            do {
                guard let endpointPort else { throw NWError.posix(.EINVAL) }
                listener = try NWListener(using: parameters, on: endpointPort)
            } catch {
                onStateChange(.failed(Self.describe(error)))
                return
            }

            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .setup:
                    break
                case .ready:
                    self.onStateChange(.running(port: listener.port?.rawValue ?? port))
                case .waiting(let error), .failed(let error):
                    self.onStateChange(.failed(Self.describe(error)))
                    self.stopLocked()
                case .cancelled:
                    break
                @unknown default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            self.listener = listener
            onStateChange(.starting)
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.async { [self] in
            let wasRunning = listener != nil
            stopLocked()
            if wasRunning {
                onStateChange(.stopped)
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        if case .posix(let code) = error as? NWError {
            return String(cString: strerror(code.rawValue))
        }
        return error.localizedDescription
    }

    private func stopLocked() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values {
            connection.cancel()
        }
        connections.removeAll()
    }

    private func accept(_ nwConnection: NWConnection) {
        let connection = HTTPServerConnection(
            connection: nwConnection,
            queue: queue,
            handler: handler
        )
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.onClose = { [weak self] in
            self?.connections[key] = nil
        }
        connection.start()
    }
}

/// One accepted TCP connection. All state is confined to the server queue.
private final class HTTPServerConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: LocalHTTPServer.Handler
    private var buffer = Data()
    private var isHandlingRequest = false
    private var isClosed = false
    private var receivedEOF = false
    var onClose: (() -> Void)?

    init(connection: NWConnection, queue: DispatchQueue, handler: @escaping LocalHTTPServer.Handler) {
        self.connection = connection
        self.queue = queue
        self.handler = handler
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func cancel() {
        close()
    }

    private func receive() {
        guard !isClosed, !receivedEOF else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
            }
            if isComplete {
                self.receivedEOF = true
            }
            if error != nil {
                self.close()
                return
            }
            self.processBuffer()
        }
    }

    private func processBuffer() {
        guard !isHandlingRequest, !isClosed else { return }
        switch HTTPRequestParser.parse(buffer) {
        case .incomplete:
            if receivedEOF {
                close()
            } else {
                receive()
            }
        case .failure(let status):
            let response = HTTPResponse.json(["error": .string(HTTPResponse.reasonPhrase(for: status))], status: status)
            send(response, closeConnection: true)
        case .request(let request, let consumedBytes):
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumedBytes))
            isHandlingRequest = true
            let handler = handler
            Task { [weak self] in
                let response = await handler(request)
                guard let self else { return }
                self.queue.async {
                    self.isHandlingRequest = false
                    self.send(response, closeConnection: request.wantsConnectionClose || self.receivedEOF)
                }
            }
        }
    }

    private func send(_ response: HTTPResponse, closeConnection: Bool) {
        guard !isClosed else { return }
        connection.send(
            content: response.serialized(closeConnection: closeConnection),
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil || closeConnection {
                    self.close()
                } else {
                    self.processBuffer()
                }
            }
        )
    }

    private func close() {
        guard !isClosed else { return }
        isClosed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        let onClose = onClose
        self.onClose = nil
        onClose?()
    }
}
