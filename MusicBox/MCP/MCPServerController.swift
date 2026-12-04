import Foundation
import Network
import Observation

/// Owns the MCP server settings and the loopback listener lifecycle.
@MainActor
@Observable
final class MCPServerController {
    enum Status: Equatable {
        case stopped
        case starting
        case running(port: Int)
        case failed(String)
    }

    private enum Key {
        static let enabled = "MCPServer.enabled"
        static let port = "MCPServer.port"
        static let authHeaderName = "MCPServer.authHeaderName"
        static let authHeaderValue = "MCPServer.authHeaderValue"
    }

    static let defaultPort = 47_321
    static let allowedPorts = 1_024...65_535
    static let defaultAuthHeaderName = "Authorization"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let endpoint: MCPEndpoint
    @ObservationIgnored private var server: LocalHTTPServer?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isActive = false

    private(set) var status: Status = .stopped

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Key.enabled)
            updateServer()
        }
    }

    /// Values outside `allowedPorts` are rejected and keep the previous port.
    var port: Int {
        didSet {
            guard port != oldValue else { return }
            guard Self.allowedPorts.contains(port) else {
                port = oldValue
                return
            }
            defaults.set(port, forKey: Key.port)
            updateServer()
        }
    }

    var authHeaderName: String {
        didSet { defaults.set(authHeaderName, forKey: Key.authHeaderName) }
    }

    /// An empty value disables authentication.
    var authHeaderValue: String {
        didSet { defaults.set(authHeaderValue, forKey: Key.authHeaderValue) }
    }

    init(tools: any MCPToolProvider, serverVersion: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        endpoint = MCPEndpoint(tools: tools, serverVersion: serverVersion)
        isEnabled = defaults.bool(forKey: Key.enabled)

        let storedPort = defaults.object(forKey: Key.port) as? Int
        port = storedPort.flatMap { Self.allowedPorts.contains($0) ? $0 : nil } ?? Self.defaultPort
        authHeaderName = defaults.string(forKey: Key.authHeaderName) ?? Self.defaultAuthHeaderName
        if let storedValue = defaults.string(forKey: Key.authHeaderValue) {
            authHeaderValue = storedValue
        } else {
            let generated = Self.makeBearerToken()
            defaults.set(generated, forKey: Key.authHeaderValue)
            authHeaderValue = generated
        }

        endpoint.authorization = { [weak self] in self?.authorization }
    }

    /// Effective authentication requirement, or `nil` when the header name or value is empty.
    var authorization: MCPEndpoint.Authorization? {
        let name = authHeaderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = authHeaderValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !value.isEmpty else { return nil }
        return MCPEndpoint.Authorization(headerName: name, value: value)
    }

    var endpointURL: String {
        "http://127.0.0.1:\(port)\(MCPEndpoint.path)"
    }

    /// An `mcpServers` entry in the format used by Claude Code, Cursor, and similar clients.
    var clientConfiguration: String {
        var server: [String: Any] = ["type": "http", "url": endpointURL]
        if let authorization {
            server["headers"] = [authorization.headerName: authorization.value]
        }
        let configuration: [String: Any] = ["mcpServers": ["musicbox": server]]
        guard let data = try? JSONSerialization.data(
            withJSONObject: configuration,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Starts the listener when enabled. Called once the app has finished launching.
    func activate() {
        isActive = true
        updateServer()
    }

    func deactivate() {
        isActive = false
        stopServer()
    }

    func regenerateToken() {
        authHeaderValue = Self.makeBearerToken()
    }

    func respond(to request: HTTPRequest) async -> HTTPResponse {
        await endpoint.respond(to: request)
    }

    private func updateServer() {
        guard isActive, isEnabled else {
            stopServer()
            return
        }
        startServer()
    }

    private func startServer() {
        stopServer()
        generation += 1
        let generation = generation
        let endpoint = endpoint
        let server = LocalHTTPServer(
            handler: { request in
                await endpoint.respond(to: request)
            },
            onStateChange: { [weak self] state in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.apply(state, generation: generation)
                    }
                }
            }
        )
        self.server = server
        status = .starting
        server.start(port: UInt16(port))
    }

    private func stopServer() {
        generation += 1
        server?.stop()
        server = nil
        status = .stopped
    }

    private func apply(_ state: LocalHTTPServer.State, generation: Int) {
        guard generation == self.generation else { return }
        switch state {
        case .stopped:
            status = .stopped
        case .starting:
            status = .starting
        case .running(let port):
            status = .running(port: Int(port))
        case .failed(let message):
            server = nil
            status = .failed(message)
        }
    }

    private static func makeBearerToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let token = (0..<32).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }.joined()
        return "Bearer \(token)"
    }
}
