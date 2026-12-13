import Foundation
import CoreFoundation
import CryptoKit
import SwiftUI

enum MCPTransportType: String, Codable, CaseIterable, Identifiable, Sendable {
    case http
    case sse

    var id: String { rawValue }

    var title: String {
        switch self {
        case .http: "Streamable HTTP"
        case .sse: "SSE"
        }
    }
}

enum MCPConnectionStatus: String, Codable, Sendable {
    case idle
    case connecting
    case connected
    case error

    var title: String {
        switch self {
        case .idle: "未连接"
        case .connecting: "连接中"
        case .connected: "已连接"
        case .error: "错误"
        }
    }
}

enum JSONValue: Codable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var anyValue: Any {
        switch self {
        case let .string(value): value
        case let .number(value):
            Int(exactly: value).map { $0 as Any } ?? value
        case let .bool(value): value
        case let .object(value): value.mapValues(\.anyValue)
        case let .array(value): value.map(\.anyValue)
        case .null: NSNull()
        }
    }

    var objectValue: [String: Any]? {
        guard case let .object(value) = self else { return nil }
        return value.mapValues(\.anyValue)
    }

    static func fromAny(_ value: Any?) -> JSONValue {
        guard let value else { return .null }
        if value is NSNull { return .null }
        // JSONSerialization bridges both booleans and numbers through NSNumber.
        // A conditional Bool cast also accepts numeric 0/1 on Darwin.
        if let value = value as? NSNumber {
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return .bool(value.boolValue)
            }
            return .number(value.doubleValue)
        }
        if let value = value as? String { return .string(value) }
        if let value = value as? [Any] { return .array(value.map(Self.fromAny)) }
        if let value = value as? [String: Any] { return .object(value.mapValues(Self.fromAny)) }
        return .string(String(describing: value))
    }
}

struct MCPParamSpec: Codable, Hashable, Sendable {
    var name: String
    var required: Bool
    var type: String?
    var defaultValue: JSONValue?
}

enum MCPToolRouting {
    /// Stable provider-safe names keep two servers' identically named tools
    /// separate, and prevent a remote tool from shadowing a built-in tool.
    static func modelName(serverID: UUID, toolName: String) -> String {
        let readable = String(toolName.unicodeScalars.map { scalar -> Character in
            let value = scalar.value
            return (value >= 48 && value <= 57) || (value >= 65 && value <= 90)
                || (value >= 97 && value <= 122) || value == 95 || value == 45
                ? Character(String(scalar)) : "_"
        }.prefix(18))
        let digest = SHA256.hash(data: Data((serverID.uuidString + ":" + toolName).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return "mcp_" + readable + "_" + digest.prefix(40)
    }

    static func displayName(for name: String, servers: [MCPServerConfig]) -> String? {
        guard name.hasPrefix("mcp_") else { return nil }
        for server in servers {
            if let tool = server.tools.first(where: { modelName(serverID: server.id, toolName: $0.name) == name }) {
                return server.normalizedName + " · " + tool.name
            }
        }
        return nil
    }

    static func isErrorResult(_ content: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] else { return false }
        return object["type"] as? String == "tool_error"
    }
}

struct MCPToolConfig: Codable, Identifiable, Hashable, Sendable {
    var id: String { name }
    var enabled: Bool
    var name: String
    var description: String?
    var params: [MCPParamSpec]
    var schema: JSONValue?
    var needsApproval: Bool

    init(
        enabled: Bool = true,
        name: String,
        description: String? = nil,
        params: [MCPParamSpec] = [],
        schema: JSONValue? = nil,
        needsApproval: Bool = false
    ) {
        self.enabled = enabled
        self.name = name
        self.description = description
        self.params = params
        self.schema = schema
        self.needsApproval = needsApproval
    }

    var schemaObject: [String: Any]? {
        schema?.objectValue
    }
}

struct MCPServerConfig: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var enabled: Bool
    var name: String
    var transport: MCPTransportType
    var url: String
    var headers: [String: String]
    var tools: [MCPToolConfig]

    init(
        id: UUID = UUID(),
        enabled: Bool = true,
        name: String = "MCP",
        transport: MCPTransportType = .http,
        url: String = "",
        headers: [String: String] = [:],
        tools: [MCPToolConfig] = []
    ) {
        self.id = id
        self.enabled = enabled
        self.name = name
        self.transport = transport
        self.url = url
        self.headers = headers
        self.tools = tools
    }

    func hasSameConnection(as other: MCPServerConfig) -> Bool {
        id == other.id && enabled == other.enabled && transport == other.transport
            && normalizedURLString == other.normalizedURLString && headers == other.headers
    }

    var normalizedName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "MCP" : trimmed
    }

    var normalizedURLString: String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct MCPServerRuntimeState: Codable, Hashable, Sendable {
    var status: MCPConnectionStatus = .idle
    var error: String?
}

struct ToolInvocationContext: Hashable, Sendable {
    let conversationID: UUID
    let runID: UUID
    let messageID: UUID
    let persistenceEpoch: UInt64
}

enum ToolApprovalDecision: String, Sendable {
    case approved
    case denied = "approval_denied"
    case busy = "approval_busy"
    case expired = "request_expired"

    var explanation: String {
        switch self {
        case .approved: "Approved."
        case .denied: "The user denied this tool call."
        case .busy: "Another tool approval is open. This call was not executed; retry after that approval finishes."
        case .expired: "The generation was stopped or changed. This call was not executed."
        }
    }
}

struct MCPApprovalRequest: Identifiable, Hashable, Sendable {
    enum Kind: Sendable { case mcp, calendar }
    let id: UUID
    let kind: Kind
    let context: ToolInvocationContext
    let conversationTitle: String
    let toolName: String
    let argumentsPreview: String

    var title: String { kind == .mcp ? "MCP 工具调用" : "日历工具调用" }
}

/// Every closure captures the displayed request, never a mutable global slot.
struct ToolApprovalAlertModifier: ViewModifier {
    let model: AppModel
    let request: MCPApprovalRequest?

    func body(content: Content) -> some View {
        content.alert(request?.title ?? L10n.lookup("工具调用"), isPresented: Binding(
            get: { request != nil },
            set: { presented in
                if !presented, let request {
                    model.resolveToolApproval(id: request.id, decision: .denied)
                }
            }
        ), presenting: request) { request in
            Button(L10n.lookup("拒绝"), role: .destructive) {
                model.resolveToolApproval(id: request.id, decision: .denied)
            }
            Button(L10n.lookup("允许")) {
                model.resolveToolApproval(id: request.id, decision: .approved)
            }
        } message: { request in
            Text("\(request.conversationTitle)\n\(request.toolName)\n\n\(request.argumentsPreview)")
        }
    }
}

enum MCPPersistence {
    private static let serversKey = "mcp_servers_v1"
    private static let timeoutKey = "mcp_request_timeout_seconds_v1"

    static func loadServers() -> [MCPServerConfig] {
        guard let data = UserDefaults.standard.data(forKey: serversKey) else { return [] }
        return (try? JSONDecoder().decode([MCPServerConfig].self, from: data)) ?? []
    }

    static func saveServers(_ servers: [MCPServerConfig]) {
        guard let data = try? JSONEncoder().encode(servers) else { return }
        UserDefaults.standard.set(data, forKey: serversKey)
    }

    static func loadTimeoutSeconds() -> Int {
        let value = UserDefaults.standard.integer(forKey: timeoutKey)
        return value > 0 ? value : 30
    }

    static func saveTimeoutSeconds(_ value: Int) {
        UserDefaults.standard.set(max(3, value), forKey: timeoutKey)
    }
}

enum MCPClientError: LocalizedError {
    case invalidURL
    case disabled
    case httpStatus(Int, String)
    case invalidResponse
    case rpcError(String)
    case protocolError(Int, String)
    case unsupportedVersion(String)
    case toolsUnavailable
    case invalidPagination
    case responseTooLarge
    case invalidSSEEndpoint
    case interactionRequired

    var errorDescription: String? {
        switch self {
        case .invalidURL: ErrorLocalization.lookup("MCP 服务器地址无效")
        case .disabled: ErrorLocalization.lookup("MCP 服务器未启用")
        case let .httpStatus(code, body): "MCP HTTP \(code)：\(body)"
        case .invalidResponse: ErrorLocalization.lookup("MCP 服务器返回了无法识别的数据")
        case let .rpcError(message), let .protocolError(_, message): message
        case let .unsupportedVersion(version): ErrorLocalization.lookup("MCP 协议版本暂不支持") + ": " + version
        case .toolsUnavailable: ErrorLocalization.lookup("此 MCP 服务器没有提供工具")
        case .invalidPagination: ErrorLocalization.lookup("MCP 工具列表分页异常，请检查服务器")
        case .responseTooLarge: ErrorLocalization.lookup("MCP 响应过大，已停止读取")
        case .invalidSSEEndpoint: ErrorLocalization.lookup("MCP SSE 消息地址无效或与服务器来源不同")
        case .interactionRequired: ErrorLocalization.lookup("MCP 工具需要额外交互，当前暂不支持")
        }
    }
}

/// Decodes SSE framing as bytes: CRLF is one Swift Character, so splitting a
/// String on the Character "\n" does not split a CRLF stream.
private struct MCPEventDecoder {
    struct Event { let name: String; let data: String }
    private var line = Data()
    private var dataLines: [String] = []
    private var name = "message"
    private var previousWasCR = false
    private var firstLine = true
    private var eventSize = 0

    mutating func append(_ byte: UInt8) throws -> Event? {
        if byte == 10, previousWasCR { previousWasCR = false; return nil }
        previousWasCR = byte == 13
        guard byte == 10 || byte == 13 else {
            line.append(byte)
            guard line.count + eventSize <= 16 * 1024 * 1024 else { throw MCPClientError.responseTooLarge }
            return nil
        }
        guard var value = String(data: line, encoding: .utf8) else { throw MCPClientError.invalidResponse }
        line.removeAll(keepingCapacity: true)
        if firstLine { firstLine = false; if value.hasPrefix("\u{FEFF}") { value.removeFirst() } }
        if value.isEmpty {
            defer { dataLines.removeAll(keepingCapacity: true); name = "message"; eventSize = 0 }
            return dataLines.isEmpty ? nil : Event(name: name, data: dataLines.joined(separator: "\n"))
        }
        if value.hasPrefix(":") { return nil }
        let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let field = String(parts[0])
        var content = parts.count > 1 ? String(parts[1]) : ""
        if content.hasPrefix(" ") { content.removeFirst() }
        switch field {
        case "data": dataLines.append(content); eventSize += content.utf8.count + 1
        case "event": name = content
        default: break // id/retry are relevant to resumable subscriptions, not this request.
        }
        return nil
    }
}

@MainActor
enum MCPHTTPClient {
    static func listTools(server: MCPServerConfig, timeoutSeconds: Int) async throws -> [MCPToolConfig] {
        let connection = try Connection(server: server, timeoutSeconds: timeoutSeconds)
        defer { connection.close() }
        try await connection.initialize()
        var cursor: String?
        var seenCursors = Set<String>()
        var tools: [MCPToolConfig] = []
        var names = Set<String>()
        for _ in 0..<100 {
            try Task.checkCancellation()
            let result = try await connection.rpc("tools/list", params: cursor.map { ["cursor": $0] })
            guard let page = result["tools"] as? [[String: Any]] else { throw MCPClientError.invalidResponse }
            for raw in page {
                guard let tool = parseTool(raw) else { throw MCPClientError.invalidResponse }
                if names.insert(tool.name).inserted { tools.append(tool) }
            }
            guard tools.count <= 10_000 else { throw MCPClientError.invalidPagination }
            guard let next = result["nextCursor"], !(next is NSNull) else { return tools }
            guard let next = next as? String, !next.isEmpty, seenCursors.insert(next).inserted else {
                throw MCPClientError.invalidPagination
            }
            cursor = next
        }
        throw MCPClientError.invalidPagination
    }

    static func callTool(server: MCPServerConfig, toolName: String, arguments: [String: Any], timeoutSeconds: Int) async throws -> String {
        let connection = try Connection(server: server, timeoutSeconds: timeoutSeconds)
        defer { connection.close() }
        try await connection.initialize()
        // Never retry tools/call automatically: the remote action may already have run.
        let result = try await connection.rpc("tools/call", params: ["name": toolName, "arguments": arguments])
        return renderToolResult(result)
    }

    @MainActor private final class Connection {
        let server: MCPServerConfig
        let url: URL
        let session: URLSession
        var sessionID: String?
        var version = "2025-11-25"
        var modern = false
        var nextID = 0
        var endpoint: URL?
        var legacyBytes: URLSession.AsyncBytes?
        var legacyIterator: URLSession.AsyncBytes.AsyncIterator?
        var legacyDecoder = MCPEventDecoder()

        init(server: MCPServerConfig, timeoutSeconds: Int) throws {
            guard server.enabled else { throw MCPClientError.disabled }
            guard let url = URL(string: server.normalizedURLString),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
                throw MCPClientError.invalidURL
            }
            self.server = server
            self.url = url
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = TimeInterval(max(3, timeoutSeconds))
            configuration.timeoutIntervalForResource = TimeInterval(max(3, timeoutSeconds))
            session = URLSession(configuration: configuration)
        }

        func close() {
            legacyBytes?.task.cancel()
            legacyIterator = nil
            legacyBytes = nil
            session.invalidateAndCancel()
        }

        func initialize() async throws {
            if server.transport == .sse { try await openLegacyStream() }
            do {
                let result = try await rpc("initialize", params: [
                    "protocolVersion": version,
                    "capabilities": [:] as [String: Any],
                    "clientInfo": ["name": "Mocca", "version": "1.0.12"]
                ])
                guard let negotiated = result["protocolVersion"] as? String else { throw MCPClientError.invalidResponse }
                guard ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"].contains(negotiated) else {
                    throw MCPClientError.unsupportedVersion(negotiated)
                }
                version = negotiated
                guard (result["capabilities"] as? [String: Any])?["tools"] != nil else { throw MCPClientError.toolsUnavailable }
                try await post(["jsonrpc": "2.0", "method": "notifications/initialized"], expectedID: nil)
            } catch MCPClientError.protocolError(let code, _) where endpoint == nil && (code == -32601 || code == -32022) {
                // A modern-only server explicitly rejects the old handshake. Probe
                // discovery before any tool execution; ordinary server errors do not retry.
                modern = true
                version = "2026-07-28"
                sessionID = nil
                let result = try await rpc("server/discover", params: nil)
                guard (result["supportedVersions"] as? [String])?.contains(version) == true else {
                    throw MCPClientError.unsupportedVersion((result["supportedVersions"] as? [String] ?? []).joined(separator: ", "))
                }
                guard (result["capabilities"] as? [String: Any])?["tools"] != nil else { throw MCPClientError.toolsUnavailable }
            }
        }

        @discardableResult
        func rpc(_ method: String, params: [String: Any]?) async throws -> [String: Any] {
            try Task.checkCancellation()
            nextID += 1
            let id = nextID
            var payload: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
            var parameters = params ?? [:]
            if modern {
                parameters["_meta"] = [
                    "io.modelcontextprotocol/protocolVersion": version,
                    "io.modelcontextprotocol/clientInfo": ["name": "Mocca", "version": "1.0.12"],
                    "io.modelcontextprotocol/clientCapabilities": [:] as [String: Any]
                ] as [String: Any]
            }
            if !parameters.isEmpty { payload["params"] = parameters }
            return try await withTaskCancellationHandler {
                if endpoint != nil {
                    try await post(payload, expectedID: nil)
                    while let event = try await nextLegacyEvent() {
                        if let result = try await result(from: Data(event.data.utf8), expectedID: id) { return result }
                    }
                    throw MCPClientError.invalidResponse
                }
                return try await post(payload, expectedID: id)
            } onCancel: { [session] in
                session.invalidateAndCancel()
            }
        }

        private func request(to target: URL, method: String) -> URLRequest {
            var request = URLRequest(url: target)
            request.httpMethod = method
            for (key, value) in server.headers where !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            return request
        }

        @discardableResult
        private func post(_ payload: [String: Any], expectedID: Int?) async throws -> [String: Any] {
            try Task.checkCancellation()
            var request = request(to: endpoint ?? url, method: "POST")
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw MCPClientError.invalidResponse }
            if let value = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !value.isEmpty { sessionID = value }
            guard (200..<300).contains(http.statusCode) else {
                var body = Data()
                for try await byte in bytes {
                    if body.count == 8192 { break }
                    body.append(byte)
                }
                if let expectedID, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   matches(object["id"], expectedID), let error = object["error"] as? [String: Any],
                   let code = error["code"] as? Int, code == -32022 || code == -32601 {
                    throw MCPClientError.protocolError(code, error["message"] as? String ?? "MCP JSON-RPC error")
                }
                throw MCPClientError.httpStatus(http.statusCode, String(data: body, encoding: .utf8) ?? "")
            }
            guard let expectedID else { return [:] }
            let eventStream = http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true
            var decoder = MCPEventDecoder()
            var data = Data()
            var received = 0
            for try await byte in bytes {
                try Task.checkCancellation()
                received += 1
                guard received <= 32 * 1024 * 1024 else { throw MCPClientError.responseTooLarge }
                if eventStream {
                    if let event = try decoder.append(byte), let result = try await result(from: Data(event.data.utf8), expectedID: expectedID) {
                        return result
                    }
                } else { data.append(byte) }
            }
            if !eventStream, let result = try await result(from: data, expectedID: expectedID) { return result }
            throw MCPClientError.invalidResponse
        }

        private func matches(_ value: Any?, _ expected: Int) -> Bool {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
            return number.doubleValue == Double(expected)
        }

        private func result(from data: Data, expectedID: Int) async throws -> [String: Any]? {
            guard let value = try? JSONSerialization.jsonObject(with: data) else { throw MCPClientError.invalidResponse }
            let messages: [[String: Any]]
            if let object = value as? [String: Any] { messages = [object] }
            else if let batch = value as? [[String: Any]] { messages = batch }
            else { throw MCPClientError.invalidResponse }
            for message in messages {
                guard message["jsonrpc"] as? String == "2.0" else { throw MCPClientError.invalidResponse }
                if let method = message["method"] as? String {
                    if let id = message["id"], !(id is NSNull) {
                        var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
                        if method == "ping" { reply["result"] = [:] as [String: Any] }
                        else { reply["error"] = ["code": -32601, "message": "Client capability not supported"] }
                        try await post(reply, expectedID: nil)
                    }
                    continue
                }
                guard matches(message["id"], expectedID) else { continue }
                if let error = message["error"] as? [String: Any] {
                    throw MCPClientError.protocolError(error["code"] as? Int ?? -32603, error["message"] as? String ?? "MCP JSON-RPC error")
                }
                guard let result = message["result"] as? [String: Any] else { throw MCPClientError.invalidResponse }
                if let type = result["resultType"] as? String, type != "complete" {
                    throw MCPClientError.interactionRequired
                }
                return result
            }
            return nil
        }

        private func openLegacyStream() async throws {
            var request = request(to: url, method: "GET")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { bytes.task.cancel(); throw MCPClientError.invalidResponse }
            if http.statusCode == 405 || http.statusCode == 404 { bytes.task.cancel(); return }
            guard (200..<300).contains(http.statusCode),
                  http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true else {
                bytes.task.cancel()
                throw MCPClientError.httpStatus(http.statusCode, "SSE")
            }
            legacyBytes = bytes
            legacyIterator = bytes.makeAsyncIterator()
            while let event = try await nextLegacyEvent() {
                guard event.name == "endpoint" else { continue }
                guard let target = URL(string: event.data, relativeTo: url)?.absoluteURL,
                      target.scheme?.lowercased() == url.scheme?.lowercased(),
                      target.host?.lowercased() == url.host?.lowercased(), target.port == url.port,
                      target.user == nil, target.password == nil else { throw MCPClientError.invalidSSEEndpoint }
                endpoint = target
                return
            }
            throw MCPClientError.invalidSSEEndpoint
        }

        private func nextLegacyEvent() async throws -> MCPEventDecoder.Event? {
            guard var iterator = legacyIterator else { throw MCPClientError.invalidResponse }
            defer { legacyIterator = iterator }
            while let byte = try await iterator.next() {
                try Task.checkCancellation()
                if let event = try legacyDecoder.append(byte) { return event }
            }
            return nil
        }
    }

    private static func parseTool(_ raw: [String: Any]) -> MCPToolConfig? {
        guard let name = raw["name"] as? String, !name.isEmpty else { return nil }
        let schemaAny = raw["inputSchema"] as? [String: Any]
        let schema = schemaAny.map(JSONValue.fromAny)
        var params: [MCPParamSpec] = []
        if let properties = schemaAny?["properties"] as? [String: Any] {
            let required = Set((schemaAny?["required"] as? [Any] ?? []).map { String(describing: $0) })
            params = properties.map { key, value in
                let object = value as? [String: Any]
                let typeValue = object?["type"]
                let type = (typeValue as? String) ?? (typeValue as? [Any]).map { $0.map { String(describing: $0) }.joined(separator: "|") }
                return MCPParamSpec(name: key, required: required.contains(key), type: type,
                                    defaultValue: object?["default"].map(JSONValue.fromAny))
            }.sorted { $0.name < $1.name }
        }
        return MCPToolConfig(name: name, description: raw["description"] as? String, params: params, schema: schema)
    }

    private static func renderToolResult(_ result: [String: Any]) -> String {
        func json(_ value: Any) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]),
                  let text = String(data: data, encoding: .utf8) else { return String(describing: value) }
            return text
        }
        var parts: [String] = []
        for item in result["content"] as? [[String: Any]] ?? [] {
            switch item["type"] as? String {
            case "text": if let text = item["text"] as? String { parts.append(text) }
            case "resource":
                if let resource = item["resource"] as? [String: Any] {
                    parts.append(resource["text"] as? String ?? json(resource))
                }
            case "resource_link": parts.append(json(item))
            case "image", "audio":
                if let data = item["data"] as? String {
                    let type = item["type"] as? String ?? "image"
                    let mime = item["mimeType"] as? String ?? "application/octet-stream"
                    parts.append("[\(type):\(mime);base64,\(data)]")
                }
            default: parts.append(json(item))
            }
        }
        if let structured = result["structuredContent"] {
            let text = json(structured)
            if !parts.contains(text) { parts.append(text) }
        }
        if parts.isEmpty, let text = result["text"] as? String { parts.append(text) }
        let text = parts.isEmpty ? json(result) : parts.joined(separator: "\n")
        if result["isError"] as? Bool == true {
            return json(["type": "tool_error", "error": "mcp_tool_error", "message": text])
        }
        return text
    }
}

struct MCPSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var editingServer: MCPServerConfig?
    @State private var isAddingServer = false

    var body: some View {
        @Bindable var model = model
        List {
            Section {
                Stepper("请求超时：\(model.mcpRequestTimeoutSeconds) 秒", value: $model.mcpRequestTimeoutSeconds, in: 3...120, step: 3)
                    .onChange(of: model.mcpRequestTimeoutSeconds) { _, value in
                        MCPPersistence.saveTimeoutSeconds(value)
                    }
            }

            Section(L10n.lookup("服务器")) {
                if model.mcpServers.isEmpty {
                    ContentUnavailableView(L10n.lookup("还没有 MCP 服务器"), systemImage: "terminal", description: Text(L10n.lookup("添加 Streamable HTTP 或 SSE 服务器")))
                } else {
                    ForEach(model.mcpServers) { server in
                        Button {
                            editingServer = server
                        } label: {
                            MCPServerRow(server: server)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("mcp.server.\(server.id)")
                    }
                    .onDelete { offsets in
                        model.deleteMCPServers(at: offsets)
                    }
                }
            }
        }
        .settingsGroupedPageStyle()
        .navigationTitle("MCP")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isAddingServer = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(L10n.lookup("添加 MCP 服务器"))
                .accessibilityIdentifier("mcp.addServer")
            }
        }
        .sheet(isPresented: $isAddingServer) {
            NavigationStack {
                MCPServerEditorView(server: MCPServerConfig()) { server, refreshTools in
                    saveServer(server, refreshTools: refreshTools)
                }
            }
        }
        .sheet(item: $editingServer) { server in
            NavigationStack {
                MCPServerEditorView(server: server) { updated, refreshTools in
                    saveServer(updated, refreshTools: refreshTools)
                }
            }
        }
    }

    private func saveServer(_ server: MCPServerConfig, refreshTools: Bool) {
        model.upsertMCPServer(server, refreshTools: refreshTools)
        // A successful draft sync already validated this exact connection.
        if !refreshTools, server.enabled {
            model.mcpRuntimeStates[server.id] = MCPServerRuntimeState(status: .connected)
        }
    }
}

private struct MCPServerRow: View {
    @Environment(AppModel.self) private var model
    let server: MCPServerConfig

    var body: some View {
        let state = model.mcpRuntimeStates[server.id] ?? MCPServerRuntimeState()
        HStack(spacing: 12) {
            Image(systemName: "terminal")
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(server.normalizedName)
                    .foregroundStyle(.primary)
                Text(server.normalizedURLString.isEmpty ? server.transport.title : server.normalizedURLString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let error = state.error, state.status == .error {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(L10n.lookup(state.status.title))
                    .font(.caption)
                    .foregroundStyle(state.status == .connected ? .green : state.status == .error ? .red : .secondary)
                Text("\(server.tools.filter(\.enabled).count)/\(server.tools.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct MCPServerEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: MCPServerConfig
    @State private var headersText: String
    @State private var isRefreshing = false
    @State private var refreshTask: Task<Void, Never>?
    @State private var refreshID: UUID?
    @State private var synchronizedConnection: MCPServerConfig?
    @State private var syncError: String?
    let onSave: (MCPServerConfig, Bool) -> Void

    init(server: MCPServerConfig, onSave: @escaping (MCPServerConfig, Bool) -> Void) {
        _draft = State(initialValue: server)
        _headersText = State(initialValue: server.headers.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\n"))
        self.onSave = onSave
    }

    var body: some View {
        Form {
            Section {
                Toggle(L10n.lookup("启用"), isOn: $draft.enabled)
                TextField(L10n.lookup("名称"), text: $draft.name)
                    .accessibilityIdentifier("mcp.serverName")
                Picker(L10n.lookup("传输"), selection: $draft.transport) {
                    ForEach(MCPTransportType.allCases) { transport in
                        Text(L10n.lookup(transport.title)).tag(transport)
                    }
                }
                .settingsMenuPickerStyle()
                TextField(L10n.lookup("服务器地址"), text: $draft.url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityIdentifier("mcp.serverURL")
            } footer: {
                Text(L10n.lookup("支持 Streamable HTTP 和传统 SSE。连接后同步可用工具。"))
            }

            Section {
                NativeMultilineTextEditor(
                    text: $headersText,
                    font: .monospacedBody,
                    autocapitalizationType: .none,
                    autocorrectionType: .no
                )
                    .frame(minHeight: 90)
            } header: {
                Text(L10n.lookup("自定义 Header"))
            } footer: {
                Text(L10n.lookup("每行一个 Header，格式为 Key: Value。"))
            }

            Section {
                Button {
                    synchronizeTools()
                } label: {
                    Label(isRefreshing ? L10n.lookup("同步中") : L10n.lookup("同步工具"), systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(isRefreshing || !draft.enabled || draft.normalizedURLString.isEmpty)
                .accessibilityIdentifier("mcp.syncTools")
                if let syncError {
                    Text(syncError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("mcp.syncError")
                } else if hasSynchronizedConnection {
                    Label(L10n.format("已同步 %@ 个工具", [String(draft.tools.count)]), systemImage: "checkmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("mcp.syncSuccess")
                }
            } footer: {
                Text(L10n.lookup("同步仅更新当前草稿，点保存后生效。"))
            }

            Section(L10n.lookup("工具")) {
                if draft.tools.isEmpty {
                    Text(L10n.lookup("同步后会显示服务器工具"))
                        .foregroundStyle(.secondary)
                } else {
                    editableDraftRows($draft.tools) { _, tool in
                        MCPToolEditorRow(tool: tool)
                    }
                }
            }
        }
        .settingsGroupedPageStyle()
        .navigationTitle(draft.normalizedName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L10n.lookup("取消")) { dismiss() }
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("mcp.cancelServer")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(L10n.lookup("保存")) {
                    save()
                    dismiss()
                }
                    .foregroundStyle(.primary)
                    .disabled(isRefreshing || draft.normalizedURLString.isEmpty)
                    .accessibilityIdentifier("mcp.saveServer")
            }
        }
        .onChange(of: connection) { _, _ in
            cancelSynchronization()
            syncError = nil
        }
        .onDisappear { cancelSynchronization() }
    }

    // Only connection fields participate in invalidating a pending sync.
    // Name and per-tool preferences may be edited while the request runs.
    private var connection: MCPServerConfig {
        MCPServerConfig(id: draft.id, enabled: draft.enabled, transport: draft.transport,
                        url: draft.normalizedURLString, headers: parseHeaders(headersText))
    }

    private var hasSynchronizedConnection: Bool {
        synchronizedConnection?.hasSameConnection(as: connection) == true
    }

    private func synchronizeTools() {
        cancelSynchronization()
        let requestedConnection = connection
        let requestID = UUID()
        refreshID = requestID
        isRefreshing = true
        syncError = nil
        refreshTask = Task { @MainActor in
            defer {
                if refreshID == requestID {
                    isRefreshing = false
                    refreshID = nil
                    refreshTask = nil
                }
            }
            do {
                let tools = try await MCPHTTPClient.listTools(server: requestedConnection,
                                                             timeoutSeconds: model.mcpRequestTimeoutSeconds)
                guard !Task.isCancelled, refreshID == requestID,
                      requestedConnection.hasSameConnection(as: connection) else { return }
                let previous = Dictionary(draft.tools.map { ($0.name, $0) },
                                          uniquingKeysWith: { _, latest in latest })
                draft.tools = tools.map { tool in
                    guard let old = previous[tool.name] else { return tool }
                    var copy = tool
                    copy.enabled = old.enabled
                    copy.needsApproval = old.needsApproval
                    return copy
                }
                synchronizedConnection = requestedConnection
            } catch {
                guard !Task.isCancelled, refreshID == requestID else { return }
                synchronizedConnection = nil
                syncError = error.localizedDescription
            }
        }
    }

    private func cancelSynchronization() {
        refreshID = nil
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
    }

    private func save() {
        draft.headers = parseHeaders(headersText)
        onSave(draft, !hasSynchronizedConnection)
    }

    private func parseHeaders(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }
}

private struct MCPToolEditorRow: View {
    @Binding var tool: MCPToolConfig

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $tool.enabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tool.name)
                    if let description = tool.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            .accessibilityIdentifier("mcp.tool.enabled.\(tool.name)")
            Toggle("调用前询问", isOn: $tool.needsApproval)
                .font(.caption)
                .accessibilityIdentifier("mcp.tool.approval.\(tool.name)")
        }
        .padding(.vertical, 4)
    }
}

struct MCPServerSelectionView: View {
    @Environment(ChatLayoutMetrics.self) private var layoutMetrics
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let assistantID: UUID
    @State private var contentHeight: CGFloat = 180
    @State private var selectedDetent: PresentationDetent = .height(283)
    @State private var isManagingServers = false

    private var compactDetent: PresentationDetent {
        // Match the tools menu: 29-point grabber area and 62-point header.
        let height = contentHeight + 91
        guard let windowHeight = layoutMetrics.windowHeight else { return .height(height) }
        return .height(min(height, windowHeight * 0.72))
    }

    private var selectedIDs: Set<UUID> {
        Set(model.assistantProfile(id: assistantID.uuidString)?.mcpServerIDs ?? [])
    }

    private var connectedServers: [MCPServerConfig] {
        model.mcpServers.filter {
            $0.enabled && (model.mcpRuntimeStates[$0.id]?.status == .connected || !$0.tools.isEmpty)
        }
    }

    var body: some View {
        NavigationStack {
            navigationSurface
                .navigationTitle(L10n.lookup("MCP 服务器"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar)
        }
        .tint(Color(uiColor: model.themeActionUIColor))
        .presentationDetents([compactDetent, selectedDetent, .large], selection: $selectedDetent)
        .presentationDragIndicator(.hidden)
        .onAppear { selectedDetent = compactDetent }
        .onChange(of: isManagingServers) { _, managing in
            if !managing { selectedDetent = compactDetent }
        }
        .sheet(isPresented: $isManagingServers) {
            // Present at the final height instead of resizing the compact sheet
            // while NavigationStack snapshots its outgoing page for a push.
            NavigationStack {
                MCPSettingsView()
                    .toolbar(.visible, for: .navigationBar)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                isManagingServers = false
                            } label: {
                                Image(systemName: "chevron.left")
                            }
                            .accessibilityLabel(L10n.lookup("返回"))
                            .accessibilityIdentifier("mcp.closeManagement")
                        }
                    }
            }
            .tint(Color(uiColor: model.themeActionUIColor))
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private var navigationSurface: some View {
        if #available(iOS 18.0, *) {
            selectionPage.containerBackground(.clear, for: .navigation)
        } else {
            selectionPage
        }
    }

    private var selectionPage: some View {
        VStack(spacing: 0) {
            Capsule(style: .continuous)
                .fill(Color.secondary.opacity(0.44))
                .frame(width: 50, height: 5)
                .padding(.top, 12)
                .padding(.bottom, 12)

            ToolsSheetHeader(
                title: L10n.lookup("MCP 服务器"),
                back: { dismiss() },
                titleWeight: .semibold,
                backIdentifier: "mcp.closeSelection",
                trailingAction: {
                    isManagingServers = true
                },
                trailingAccessibilityLabel: L10n.lookup("管理 MCP 服务器"),
                trailingIdentifier: "mcp.manageServers"
            )

            ScrollView {
                selectionContent
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: MCPSelectionContentHeight.self,
                                                   value: ceil(proxy.size.height))
                        }
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onPreferenceChange(MCPSelectionContentHeight.self) { height in
            guard height.isFinite, height > 0, abs(height - contentHeight) > 1 else { return }
            contentHeight = height
        }
        .onChange(of: compactDetent) { previous, preferred in
            guard !isManagingServers, selectedDetent == previous else { return }
            withAnimation(.easeInOut(duration: 0.26)) { selectedDetent = preferred }
        }
    }

    @ViewBuilder
    private var selectionContent: some View {
        if connectedServers.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "hammer")
                    .font(.system(size: 32, weight: .regular))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(L10n.lookup("没有可用 MCP 服务器"))
                    .font(.system(size: 17, weight: .semibold))
                Text(L10n.lookup("点右上角＋添加并同步服务器工具"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 24)
        } else {
            VStack(spacing: 2) {
                ForEach(connectedServers) { server in
                    Toggle(isOn: Binding(
                        get: { selectedIDs.contains(server.id) },
                        set: { model.toggleMCPServer(server.id, enabled: $0, forAssistantID: assistantID) }
                    )) {
                        HStack(spacing: 15) {
                            Image(systemName: "hammer")
                                .font(.system(size: 22, weight: .medium))
                                .frame(width: 31)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.normalizedName)
                                    .font(.system(size: 18, weight: .medium))
                                    .lineLimit(2)
                                Text(L10n.format("%@/%@ 个工具", [String(server.tools.filter(\.enabled).count), String(server.tools.count)]))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .tint(Color(uiColor: model.themeSwitchUIColor))
                    .padding(.horizontal, 15)
                    .frame(minHeight: 56)
                    .accessibilityIdentifier("mcp.selection.\(server.id)")
                }
            }
        }
    }
}

private struct MCPSelectionContentHeight: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
