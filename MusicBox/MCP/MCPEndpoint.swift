import Foundation

struct MCPToolDefinition {
    let name: String
    let title: String
    let description: String
    let inputSchema: MCPJSON
    let annotations: MCPJSON

    var json: MCPJSON {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": annotations,
        ]
    }
}

struct MCPToolResult: Equatable {
    let structuredContent: MCPJSON?
    let text: String
    let isError: Bool

    static func success(_ value: MCPJSON) -> MCPToolResult {
        MCPToolResult(structuredContent: value, text: value.encodedString(), isError: false)
    }

    static func failure(_ message: String) -> MCPToolResult {
        MCPToolResult(structuredContent: nil, text: message, isError: true)
    }

    var json: MCPJSON {
        var result: [String: MCPJSON] = [
            "content": [["type": "text", "text": .string(text)]],
            "isError": .bool(isError),
        ]
        if let structuredContent {
            result["structuredContent"] = structuredContent
        }
        return .object(result)
    }
}

@MainActor
protocol MCPToolProvider: AnyObject {
    var tools: [MCPToolDefinition] { get }
    /// Returns `nil` when no tool has the given name.
    func callTool(named name: String, arguments: [String: MCPJSON]) async -> MCPToolResult?
}

/// Stateless MCP Streamable HTTP endpoint. Every POST carries one JSON-RPC message (or a
/// legacy batch) and receives a single `application/json` response.
@MainActor
final class MCPEndpoint {
    struct Authorization: Equatable, Sendable {
        let headerName: String
        let value: String
    }

    static let path = "/mcp"
    static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private let tools: any MCPToolProvider
    private let serverVersion: String
    var authorization: () -> Authorization? = { nil }

    init(tools: any MCPToolProvider, serverVersion: String) {
        self.tools = tools
        self.serverVersion = serverVersion
    }

    func respond(to request: HTTPRequest) async -> HTTPResponse {
        if let origin = request.header("origin"), !Self.isLoopbackOrigin(origin) {
            return .json(["error": "Origin not allowed"], status: 403)
        }
        guard request.path == Self.path || request.path == Self.path + "/" else {
            return .json(["error": "Not found"], status: 404)
        }
        if let authorization = authorization() {
            guard let provided = request.header(authorization.headerName),
                Self.constantTimeEquals(provided, authorization.value)
            else {
                return .json(["error": "Unauthorized"], status: 401)
            }
        }
        guard request.method == "POST" else {
            var response = HTTPResponse.json(["error": "Method not allowed"], status: 405)
            response.headers.append(("Allow", "POST"))
            return response
        }
        if let version = request.header("mcp-protocol-version"),
            !Self.supportedProtocolVersions.contains(version)
        {
            return .json(
                Self.errorResponse(id: .null, code: -32600, message: "Unsupported MCP-Protocol-Version: \(version)"),
                status: 400
            )
        }

        let message: MCPJSON
        do {
            message = try MCPJSON.decode(request.body)
        } catch {
            return .json(Self.errorResponse(id: .null, code: -32700, message: "Parse error"), status: 400)
        }

        switch message {
        case .object:
            guard let response = await handle(message) else { return HTTPResponse(status: 202) }
            return .json(response)
        case .array(let messages) where !messages.isEmpty:
            var responses: [MCPJSON] = []
            for message in messages {
                if let response = await handle(message) {
                    responses.append(response)
                }
            }
            return responses.isEmpty ? HTTPResponse(status: 202) : .json(.array(responses))
        default:
            return .json(Self.errorResponse(id: .null, code: -32600, message: "Invalid Request"), status: 400)
        }
    }

    /// Handles one JSON-RPC message. Notifications and client responses produce no reply.
    func handle(_ message: MCPJSON) async -> MCPJSON? {
        guard let object = message.objectValue else {
            return Self.errorResponse(id: .null, code: -32600, message: "Invalid Request")
        }
        guard let method = object["method"]?.stringValue else {
            if object["result"] != nil || object["error"] != nil {
                return nil
            }
            return Self.errorResponse(id: object["id"] ?? .null, code: -32600, message: "Invalid Request")
        }
        guard let id = object["id"], id != .null else {
            return nil
        }
        switch id {
        case .string, .integer:
            break
        default:
            return Self.errorResponse(id: .null, code: -32600, message: "Invalid request id")
        }
        if let params = object["params"], params.objectValue == nil {
            return Self.errorResponse(id: id, code: -32602, message: "params must be an object")
        }
        let params = object["params"]?.objectValue ?? [:]

        switch method {
        case "initialize":
            return Self.resultResponse(id: id, result: initializeResult(params))
        case "ping":
            return Self.resultResponse(id: id, result: [:])
        case "tools/list":
            return Self.resultResponse(id: id, result: ["tools": .array(tools.tools.map(\.json))])
        case "tools/call":
            guard let name = params["name"]?.stringValue else {
                return Self.errorResponse(id: id, code: -32602, message: "Missing tool name")
            }
            if let arguments = params["arguments"], arguments != .null, arguments.objectValue == nil {
                return Self.errorResponse(id: id, code: -32602, message: "Tool arguments must be an object")
            }
            let arguments = params["arguments"]?.objectValue ?? [:]
            guard let result = await tools.callTool(named: name, arguments: arguments) else {
                return Self.errorResponse(id: id, code: -32602, message: "Unknown tool: \(name)")
            }
            return Self.resultResponse(id: id, result: result.json)
        default:
            return Self.errorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func initializeResult(_ params: [String: MCPJSON]) -> MCPJSON {
        let requested = params["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
            ?? Self.supportedProtocolVersions[0]
        return [
            "protocolVersion": .string(version),
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": [
                "name": "musicbox",
                "title": "MusicBox",
                "version": .string(serverVersion),
            ],
            "instructions": """
                Tools act on the NetEase Cloud Music account signed in to MusicBox. \
                Use search_songs to find song IDs, list_playlists to find playlist IDs, list_playlist_songs \
                to see which songs in a playlist have no cloud file, and list_cloud_files to find \
                cloud_song_id values for matching or unmatching cloud songs. \
                upload_to_cloud returns job IDs immediately; poll get_transfer_status for each upload's \
                cloud_song_id.
                """,
        ]
    }

    static func resultResponse(id: MCPJSON, result: MCPJSON) -> MCPJSON {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func errorResponse(id: MCPJSON, code: Int64, message: String) -> MCPJSON {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .integer(code), "message": .string(message)]]
    }

    static func isLoopbackOrigin(_ origin: String) -> Bool {
        guard let host = URLComponents(string: origin)?.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference = UInt8(truncatingIfNeeded: left.count ^ right.count)
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            difference |= l ^ r
        }
        return difference == 0 && left.count == right.count
    }
}
