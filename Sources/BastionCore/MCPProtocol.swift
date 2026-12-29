import Foundation

/// Strictly Sendable JSON value used across MCP requests, schemas, and responses.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let v): v
        case .double(let d) where d.rounded() == d && d >= Double(Int.min) && d <= Double(Int.max): Int(d)
        default: nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    public func toFoundation() -> Any {
        switch self {
        case .null: NSNull()
        case .bool(let v): v
        case .int(let v): v
        case .double(let v): v
        case .string(let v): v
        case .array(let items): items.map { $0.toFoundation() }
        case .object(let dict): dict.mapValues { $0.toFoundation() }
        }
    }

    public static func fromFoundation(_ raw: Any) -> JSONValue? {
        switch raw {
        case is NSNull:
            return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let doubleVal = number.doubleValue
            if doubleVal.rounded() == doubleVal,
               !CFNumberIsFloatType(number),
               doubleVal >= Double(Int.min), doubleVal <= Double(Int.max) {
                return .int(number.intValue)
            }
            return .double(doubleVal)
        case let str as String:
            return .string(str)
        case let arr as [Any]:
            var out: [JSONValue] = []
            out.reserveCapacity(arr.count)
            for item in arr {
                guard let converted = fromFoundation(item) else { return nil }
                out.append(converted)
            }
            return .array(out)
        case let dict as [String: Any]:
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let converted = fromFoundation(v) else { return nil }
                out[k] = converted
            }
            return .object(out)
        default:
            return nil
        }
    }

    public func encodedJSON(pretty: Bool = false) throws -> Data {
        var options: JSONSerialization.WritingOptions = [.sortedKeys]
        if pretty { options.insert(.prettyPrinted) }
        return try JSONSerialization.data(withJSONObject: toFoundation(), options: options)
    }

    public static func decodeJSON(_ data: Data) throws -> JSONValue {
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard let value = fromFoundation(obj) else { throw NativeBridgeError.invalidMessage }
        return value
    }
}

public struct MCPToolDefinition: Equatable, Sendable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    public func toJSON() -> JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
        ])
    }
}

public struct MCPToolResult: Equatable, Sendable {
    public let payload: JSONValue
    public let isError: Bool

    public init(payload: JSONValue, isError: Bool = false) {
        self.payload = payload
        self.isError = isError
    }

    public static func success(_ fields: [String: JSONValue]) -> MCPToolResult {
        MCPToolResult(payload: .object(fields), isError: false)
    }

    public static func failure(code: String, message: String, extra: [String: JSONValue] = [:]) -> MCPToolResult {
        var dict = extra
        dict["ok"] = .bool(false)
        dict["code"] = .string(code)
        dict["message"] = .string(message)
        return MCPToolResult(payload: .object(dict), isError: true)
    }
}

public enum BastionMCPTools {
    public static let serverName = "bastion"
    public static let serverVersion = "0.1.0"
    public static let supportedProtocolVersions = ["2025-03-26", "2024-11-05"]

    private static var gatewayProperty: JSONValue {
        .object([
            "type": .string("string"),
            "description": .string("Target bastion gateway host: bastion.example.com (public cloud) or bastion-internal.example.com (private cloud). Defaults to the currently selected gateway."),
            "enum": .array(GatewayPolicy.supported.map { .string($0.host) }),
        ])
    }

    public static let definitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "get_status",
            description: "Return Bastion app status, selected gateway, per-gateway status messages, Ego extension connection status, busy state, active tunnel counts, and DataGrip target project/running status.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "list_gateways",
            description: "List supported bastion gateways (public cloud bastion.example.com and private cloud bastion-internal.example.com) with discovered MySQL resource counts, active tunnel counts, and verified handshake counts.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "list_resources",
            description: "List discovered MySQL resources and active database tunnels with fixed local loopback ports, health status, error details, and matching DataGrip data source names. Never returns passwords, tickets, or Keychain secrets.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "gateway": gatewayProperty,
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Optional case-insensitive filter matching resource name, remote host, account name, local port, or DataGrip source name."),
                    ]),
                    "onlyActive": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, return only currently listening/active tunnels."),
                    ]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "probe_tunnel",
            description: "Run a read-only MySQL protocol greeting probe (no credentials or SQL sent) against one active tunnel (by id or localPort) or all active MySQL tunnels on a gateway to check whether the tunnel is alive or stalled.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Tunnel identity from list_resources."),
                    ]),
                    "localPort": .object([
                        "type": .string("integer"),
                        "description": .string("Local 127.0.0.1 listening port of an active MySQL tunnel."),
                    ]),
                    "gateway": gatewayProperty,
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "launch_app",
            description: "Launch Bastion.app if it is not currently running and wait for its local MCP control socket to become ready.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "activate": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to bring the Bastion window to the foreground (default false)."),
                    ]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "open_portal",
            description: "Open the bastion web portal for a gateway in Ego Lite and probe the Ego extension state (ready, needs-login, busy, or needs-interaction).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "gateway": gatewayProperty,
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "login_portal",
            description: "Run Bastion's guarded single-shot portal login in Ego Lite using credentials stored in Keychain (credentials stay inside Bastion and Ego native messaging and are never returned to MCP). Stops immediately if CAPTCHA or manual interaction is required.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "gateway": gatewayProperty,
                    "foreground": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to bring Ego Lite to the foreground (default false)."),
                    ]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "connect_mysql",
            description: "Connect or refresh all MySQL tunnels on a bastion gateway via the Ego extension (reusing existing login or running one guarded login if needed), wait for handshake checks, and return updated tunnel status.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "gateway": gatewayProperty,
                    "foreground": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to bring Ego Lite to the foreground (default false)."),
                    ]),
                    "waitForProbeSeconds": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum seconds to wait for in-flight tunnel handshake probes to settle after session handoff (0-30, default 12)."),
                    ]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "stop_tunnel",
            description: "Stop a single active database tunnel by id or localPort.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Tunnel identity from list_resources."),
                    ]),
                    "localPort": .object([
                        "type": .string("integer"),
                        "description": .string("Local 127.0.0.1 listening port of the active tunnel."),
                    ]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "stop_all_tunnels",
            description: "Stop all active tunnels on a specific gateway, or across all gateways if gateway is omitted.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "gateway": gatewayProperty,
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: "sync_datagrip",
            description: "Synchronize active Bastion tunnels and PasswordSafe credentials to DataGrip via DataGrip's supported CLI. Because syncing requires DataGrip to be closed (which interrupts datagrip-mcp), this tool refuses to terminate a running DataGrip unless allowRestartDataGrip is explicitly set to true.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "gateway": gatewayProperty,
                    "ids": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Optional list of specific active tunnel IDs to synchronize. Defaults to all active MySQL tunnels on the gateway."),
                    ]),
                    "allowRestartDataGrip": .object([
                        "type": .string("boolean"),
                        "description": .string("Must be explicitly true to gracefully quit and reopen DataGrip when DataGrip is currently running (default false)."),
                    ]),
                    "customDriverId": .object([
                        "type": .string("string"),
                        "description": .string("Optional DataGrip JDBC driver ID required only for GaussDB or DM connections."),
                    ]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
    ]

    public static let validToolNames: Set<String> = Set(definitions.map(\.name))
}

public enum MCPProtocol {
    public typealias ToolExecutor = @Sendable (_ name: String, _ arguments: [String: JSONValue]) async -> MCPToolResult

    /// Process a single JSON-RPC 2.0 message. Returns `nil` for notifications (no response expected).
    public static func handleMessage(_ data: Data, executeTool: ToolExecutor) async -> Data? {
        let message: JSONValue
        do {
            message = try JSONValue.decodeJSON(data)
        } catch {
            return encodeError(id: .null, code: -32700, message: "Parse error")
        }
        guard case .object(let obj) = message else {
            return encodeError(id: .null, code: -32600, message: "Invalid Request")
        }
        let id = obj["id"]
        guard obj["jsonrpc"]?.stringValue == "2.0", let method = obj["method"]?.stringValue else {
            return id.flatMap { encodeError(id: $0, code: -32600, message: "Invalid Request") }
        }

        // JSON-RPC notifications have no "id" and must not produce a response.
        guard let requestID = id else {
            return nil
        }

        switch method {
        case "initialize":
            let requested = obj["params"]?["protocolVersion"]?.stringValue
            let negotiated = (requested != nil && BastionMCPTools.supportedProtocolVersions.contains(requested!))
                ? requested!
                : BastionMCPTools.supportedProtocolVersions[0]
            let result: JSONValue = .object([
                "protocolVersion": .string(negotiated),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                ]),
                "serverInfo": .object([
                    "name": .string(BastionMCPTools.serverName),
                    "version": .string(BastionMCPTools.serverVersion),
                ]),
            ])
            return encodeResult(id: requestID, result: result)

        case "ping":
            return encodeResult(id: requestID, result: .object([:]))

        case "tools/list":
            let tools = BastionMCPTools.definitions.map { $0.toJSON() }
            return encodeResult(id: requestID, result: .object(["tools": .array(tools)]))

        case "tools/call":
            guard let params = obj["params"]?.objectValue,
                  let name = params["name"]?.stringValue else {
                return encodeError(id: requestID, code: -32602, message: "Missing tool name")
            }
            guard BastionMCPTools.validToolNames.contains(name) else {
                return encodeError(id: requestID, code: -32602, message: "Unknown tool: \(name)")
            }
            let args: [String: JSONValue]
            if let rawArgs = params["arguments"] {
                guard case .object(let dict) = rawArgs else {
                    return encodeError(id: requestID, code: -32602, message: "Tool arguments must be a JSON object")
                }
                args = dict
            } else {
                args = [:]
            }
            let outcome = await executeTool(name, args)
            let text: String
            if let encoded = try? outcome.payload.encodedJSON(pretty: true),
               let rendered = String(data: encoded, encoding: .utf8) {
                text = rendered
            } else {
                text = "{\"ok\":false,\"code\":\"encode-failed\"}"
            }
            let result: JSONValue = .object([
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string(text),
                    ]),
                ]),
                "isError": .bool(outcome.isError),
            ])
            return encodeResult(id: requestID, result: result)

        default:
            return encodeError(id: requestID, code: -32601, message: "Method not found: \(method)")
        }
    }

    public static func encodeResult(id: JSONValue, result: JSONValue) -> Data? {
        let envelope: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result,
        ])
        return try? envelope.encodedJSON(pretty: false)
    }

    public static func encodeError(id: JSONValue, code: Int, message: String) -> Data? {
        let envelope: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ])
        return try? envelope.encodedJSON(pretty: false)
    }
}
