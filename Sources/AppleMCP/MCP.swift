import Foundation

/// Stateless MCP server over Streamable HTTP (JSON responses, no SSE).
final class MCPServer {
    static let version = "0.1.0"
    private static let supportedProtocols = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private let data: AppleData
    init(data: AppleData) { self.data = data }

    // MARK: HTTP entry

    func handle(_ req: HTTPRequest, token: String) async -> HTTPResponse {
        guard req.path == "/mcp" else { return .text("Not found", status: 404) }
        guard TokenStore.authorize(header: req.headers["authorization"], token: token) else {
            return .text("Unauthorized", status: 401, headers: ["WWW-Authenticate": "Bearer realm=\"apple-mcp\""])
        }
        guard req.method == "POST" else {
            return .text("Method not allowed", status: 405, headers: ["Allow": "POST"])
        }
        guard let json = try? JSONSerialization.jsonObject(with: req.body) else {
            return .json(Self.error(id: NSNull(), code: -32700, message: "Parse error"), status: 400)
        }

        if let batch = json as? [Any] {
            var responses: [Any] = []
            for item in batch { if let r = await handleMessage(item) { responses.append(r) } }
            return responses.isEmpty ? HTTPResponse(status: 202) : .json(responses)
        }
        if let r = await handleMessage(json) { return .json(r) }
        return HTTPResponse(status: 202)
    }

    // MARK: JSON-RPC

    private func handleMessage(_ message: Any) async -> [String: Any]? {
        guard let msg = message as? [String: Any], let method = msg["method"] as? String else {
            // Responses from the client or garbage: nothing to reply to.
            return nil
        }
        guard let id = msg["id"] else { return nil }  // notification
        let params = msg["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = Self.supportedProtocols.contains(requested) ? requested : Self.supportedProtocols[0]
            return Self.result(id: id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "apple-mcp", "version": Self.version],
                "instructions": "Read-only access to the user's Apple Calendar and Reminders. Dates are returned in the server's local time zone (\(TimeZone.current.identifier)).",
            ])
        case "ping":
            return Self.result(id: id, [:])
        case "tools/list":
            return Self.result(id: id, ["tools": Tools.definitions])
        case "tools/call":
            guard let name = params["name"] as? String else {
                return Self.error(id: id, code: -32602, message: "Missing tool name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            guard Tools.names.contains(name) else {
                return Self.error(id: id, code: -32602, message: "Unknown tool: \(name)")
            }
            do {
                let output = try await Tools.call(name, args: args, data: data)
                let text = String(data: try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), encoding: .utf8) ?? "{}"
                return Self.result(id: id, ["content": [["type": "text", "text": text]], "structuredContent": output])
            } catch {
                return Self.result(id: id, ["content": [["type": "text", "text": "Error: \(error)"]], "isError": true])
            }
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func result(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func error(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }
}

// MARK: - Tools

enum Tools {
    private static let readOnly: [String: Any] = ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]

    static let definitions: [[String: Any]] = [
        [
            "name": "list_reminder_lists",
            "title": "List reminder lists",
            "description": "List all Apple Reminders lists.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
            "annotations": readOnly,
        ],
        [
            "name": "list_reminders",
            "title": "List reminders",
            "description": "List Apple Reminders, sorted by due date (undated last). Defaults to incomplete reminders across all lists.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "lists": ["type": "array", "items": ["type": "string"], "description": "Reminder list names or ids. Omit for all lists."],
                    "status": ["type": "string", "enum": ["incomplete", "completed", "all"], "default": "incomplete"],
                    "dueAfter": ["type": "string", "description": "Only reminders due at/after this ISO 8601 date/time (excludes undated)."],
                    "dueBefore": ["type": "string", "description": "Only reminders due before this ISO 8601 date/time (excludes undated)."],
                    "search": ["type": "string", "description": "Case-insensitive text match on title and notes."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 1000, "default": 100],
                ],
            ],
            "annotations": readOnly,
        ],
        [
            "name": "list_calendars",
            "title": "List calendars",
            "description": "List all Apple Calendar calendars.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
            "annotations": readOnly,
        ],
        [
            "name": "list_events",
            "title": "List calendar events",
            "description": "List Apple Calendar events overlapping a time range (recurring events are expanded). Defaults to today through 7 days from now.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "start": ["type": "string", "description": "Range start, ISO 8601 (e.g. 2026-11-29 or 2026-11-29T09:00:00+01:00). Default: start of today."],
                    "end": ["type": "string", "description": "Range end, ISO 8601. Default: start + 7 days. Max span 4 years."],
                    "calendars": ["type": "array", "items": ["type": "string"], "description": "Calendar names or ids. Omit for all calendars."],
                    "search": ["type": "string", "description": "Case-insensitive text match on title, location and notes."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 2000, "default": 200],
                ],
            ],
            "annotations": readOnly,
        ],
    ]

    static let names = Set(definitions.compactMap { $0["name"] as? String })

    static func call(_ name: String, args: [String: Any], data: AppleData) async throws -> [String: Any] {
        switch name {
        case "list_reminder_lists":
            return ["lists": try await data.calendars(for: .reminder)]
        case "list_calendars":
            return ["calendars": try await data.calendars(for: .event)]
        case "list_reminders":
            let reminders = try await data.reminders(
                lists: try stringArray(args, "lists"),
                status: args["status"] as? String ?? "incomplete",
                dueAfter: try (args["dueAfter"] as? String).map { try DateInput.parse($0, field: "dueAfter") },
                dueBefore: try (args["dueBefore"] as? String).map { try DateInput.parse($0, field: "dueBefore") },
                search: args["search"] as? String,
                limit: try limit(args, default: 100, max: 1000)
            )
            return ["count": reminders.count, "reminders": reminders]
        case "list_events":
            let start = try (args["start"] as? String).map { try DateInput.parse($0, field: "start") }
                ?? Calendar.current.startOfDay(for: Date())
            let end = try (args["end"] as? String).map { try DateInput.parse($0, field: "end") }
                ?? Calendar.current.date(byAdding: .day, value: 7, to: start)!
            let events = try await data.events(
                start: start, end: end,
                calendars: try stringArray(args, "calendars"),
                search: args["search"] as? String,
                limit: try limit(args, default: 200, max: 2000)
            )
            return ["count": events.count, "start": AppleData.iso(start), "end": AppleData.iso(end), "events": events]
        default:
            throw ToolError("Unknown tool \(name)")
        }
    }

    private static func stringArray(_ args: [String: Any], _ key: String) throws -> [String]? {
        guard let value = args[key], !(value is NSNull) else { return nil }
        if let s = value as? String { return [s] }
        guard let arr = value as? [String] else { throw ToolError("\(key) must be an array of strings") }
        return arr
    }

    private static func limit(_ args: [String: Any], default def: Int, max: Int) throws -> Int {
        guard let value = args["limit"], !(value is NSNull) else { return def }
        guard let n = (value as? NSNumber)?.intValue, n >= 1 else { throw ToolError("limit must be a positive integer") }
        return min(n, max)
    }
}
