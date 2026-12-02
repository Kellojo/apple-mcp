import Foundation

/// Stateless MCP server over Streamable HTTP (JSON responses, no SSE).
final class MCPServer {
    static let version = "0.1.0"
    private static let supportedProtocols = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private let data: AppleData
    private let host: String
    private let port: UInt16
    init(data: AppleData, host: String, port: UInt16) {
        self.data = data
        self.host = host
        self.port = port
    }

    // MARK: HTTP entry

    func handle(_ req: HTTPRequest, token: String) async -> HTTPResponse {
        let authorized = TokenStore.authorize(header: req.headers["authorization"], token: token)
        let unauthorizedResponse = HTTPResponse.text("Unauthorized", status: 401, headers: ["WWW-Authenticate": "Bearer realm=\"apple-mcp\""])

        if req.path == "/stats" {
            guard authorized else { return unauthorizedResponse }
            return .json(Stats.shared.snapshot(extra: [
                "version": Self.version,
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "host": host,
                "port": Int(port),
                "readOnly": !Tools.writeEnabled,
                "permissions": ["calendars": data.accessStatus(.event), "reminders": data.accessStatus(.reminder)],
            ]))
        }
        guard req.path == "/mcp" else { return .text("Not found", status: 404) }
        guard authorized else {
            Stats.shared.recordUnauthorized()
            return unauthorizedResponse
        }
        Stats.shared.recordRequest(client: Self.clientName(req))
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
                "instructions": (Tools.writeEnabled ? "Read and write access" : "Read-only access") + " to the user's Apple Calendar and Reminders. Dates are returned in the server's local time zone (\(TimeZone.current.identifier)).",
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
                let output: [String: Any]
                do {
                    output = try await Tools.call(name, args: args, data: data)
                    Stats.shared.recordToolCall(name, ok: true)
                } catch {
                    Stats.shared.recordToolCall(name, ok: false)
                    throw error
                }
                let text = String(data: try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), encoding: .utf8) ?? "{}"
                return Self.result(id: id, ["content": [["type": "text", "text": text]], "structuredContent": output])
            } catch {
                return Self.result(id: id, ["content": [["type": "text", "text": "Error: \(error)"]], "isError": true])
            }
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    /// Requests proxied by `tailscale serve` carry the caller's identity; everything else is local.
    private static func clientName(_ req: HTTPRequest) -> String {
        if let name = req.headers["tailscale-user-name"], !name.isEmpty { return "\(name) (Tailscale)" }
        if let login = req.headers["tailscale-user-login"], !login.isEmpty { return "\(login) (Tailscale)" }
        if let fwd = req.headers["x-forwarded-for"]?.split(separator: ",").first {
            return "\(fwd.trimmingCharacters(in: .whitespaces)) (Tailscale)"
        }
        return "local"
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

    static var writeEnabled = true

    static var definitions: [[String: Any]] { readTools + (writeEnabled ? writeTools : []) }
    static var names: Set<String> { Set(definitions.compactMap { $0["name"] as? String }) }

    private static let write: [String: Any] = ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": false]
    private static let destructive: [String: Any] = ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false]

    private static let date = ["type": "string", "description": "ISO 8601: 2026-12-24 (date only) or 2026-12-24T18:00 / 2026-12-24T18:00:00+01:00. No zone = server local time."]
    private static let span: [String: Any] = ["type": "string", "enum": ["this", "future"], "default": "this", "description": "For recurring events: change only this occurrence or this and all future ones."]
    private static let occurrence = ["type": "string", "description": "For recurring events: the occurrence's start (the 'start' value from list_events). Omit for non-recurring events."]
    private static let nullableString: [String: Any] = ["type": ["string", "null"]]

    private static let reminderFields: [String: Any] = [
        "title": ["type": "string"],
        "list": ["type": "string", "description": "Reminder list name or id. Default for new reminders: your default list."],
        "notes": nullableString,
        "due": ["type": ["string", "null"], "description": "Due date. Date only = all-day; with a time, an alert is set at that time. null clears it."],
        "priority": ["type": "string", "enum": ["none", "low", "medium", "high"]],
        "url": nullableString,
    ]

    private static let eventFields: [String: Any] = [
        "title": ["type": "string"],
        "start": date,
        "end": ["type": "string", "description": "ISO 8601. Default: start + 1 hour (or the same day for all-day). For all-day events a date-only end is inclusive."],
        "allDay": ["type": "boolean"],
        "calendar": ["type": "string", "description": "Calendar name or id. Default for new events: your default calendar."],
        "location": nullableString,
        "notes": nullableString,
        "url": nullableString,
    ]

    static let writeTools: [[String: Any]] = [
        [
            "name": "create_reminder", "title": "Create reminder",
            "description": "Create an Apple Reminder.",
            "inputSchema": ["type": "object", "properties": reminderFields, "required": ["title"]],
            "annotations": write,
        ],
        [
            "name": "update_reminder", "title": "Update reminder",
            "description": "Update a reminder by id (from list_reminders): change fields, move it to another list, or mark it completed/incomplete. Only the fields you pass are changed.",
            "inputSchema": ["type": "object", "properties": reminderFields.merging([
                "id": ["type": "string"],
                "completed": ["type": "boolean"],
            ]) { $1 }, "required": ["id"]],
            "annotations": destructive,
        ],
        [
            "name": "delete_reminder", "title": "Delete reminder",
            "description": "Permanently delete a reminder by id.",
            "inputSchema": ["type": "object", "properties": ["id": ["type": "string"]], "required": ["id"]],
            "annotations": destructive,
        ],
        [
            "name": "create_event", "title": "Create calendar event",
            "description": "Create an Apple Calendar event.",
            "inputSchema": ["type": "object", "properties": eventFields, "required": ["title", "start"]],
            "annotations": write,
        ],
        [
            "name": "update_event", "title": "Update calendar event",
            "description": "Update an event by id (from list_events). Only the fields you pass are changed.",
            "inputSchema": ["type": "object", "properties": eventFields.merging([
                "id": ["type": "string"],
                "occurrenceStart": occurrence,
                "span": span,
            ]) { $1 }, "required": ["id"]],
            "annotations": destructive,
        ],
        [
            "name": "delete_event", "title": "Delete calendar event",
            "description": "Delete an event by id (from list_events).",
            "inputSchema": ["type": "object", "properties": [
                "id": ["type": "string"],
                "occurrenceStart": occurrence,
                "span": span,
            ], "required": ["id"]],
            "annotations": destructive,
        ],
    ]

    static let readTools: [[String: Any]] = [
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
            "description": "List Apple Reminders, sorted by due date (undated last). Defaults to incomplete reminders across all lists. The response has total/truncated; page with offset.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "lists": ["type": "array", "items": ["type": "string"], "description": "Reminder list names or ids. Omit for all lists."],
                    "status": ["type": "string", "enum": ["incomplete", "completed", "all"], "default": "incomplete"],
                    "dueAfter": ["type": "string", "description": "Only reminders due at/after this ISO 8601 date/time (excludes undated)."],
                    "dueBefore": ["type": "string", "description": "Only reminders due before this ISO 8601 date/time (excludes undated)."],
                    "search": ["type": "string", "description": "Case-insensitive text match on title and notes."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 1000, "default": 100],
                    "offset": ["type": "integer", "minimum": 0, "default": 0, "description": "Skip this many results (use with 'total'/'truncated' in the response to fetch more)."],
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
            "description": "List Apple Calendar events overlapping a time range (recurring events are expanded). Defaults to today through 7 days from now. The response has total/truncated; page with offset.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "start": ["type": "string", "description": "Range start, ISO 8601 (e.g. 2026-11-29 or 2026-11-29T09:00:00+01:00). Default: start of today."],
                    "end": ["type": "string", "description": "Range end, ISO 8601. Default: start + 7 days. Max span 4 years."],
                    "calendars": ["type": "array", "items": ["type": "string"], "description": "Calendar names or ids. Omit for all calendars."],
                    "search": ["type": "string", "description": "Case-insensitive text match on title, location and notes."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 2000, "default": 200],
                    "offset": ["type": "integer", "minimum": 0, "default": 0, "description": "Skip this many results (use with 'total'/'truncated' in the response to fetch more)."],
                ],
            ],
            "annotations": readOnly,
        ],
    ]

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
                offset: try offset(args),
                limit: try limit(args, default: 100, max: 1000)
            )
            return page(reminders, key: "reminders", offset: try offset(args))
        case "list_events":
            let start = try (args["start"] as? String).map { try DateInput.parse($0, field: "start") }
                ?? Calendar.current.startOfDay(for: Date())
            let end = try (args["end"] as? String).map { try DateInput.parse($0, field: "end") }
                ?? Calendar.current.date(byAdding: .day, value: 7, to: start)!
            let events = try await data.events(
                start: start, end: end,
                calendars: try stringArray(args, "calendars"),
                search: args["search"] as? String,
                offset: try offset(args),
                limit: try limit(args, default: 200, max: 2000)
            )
            return page(events, key: "events", offset: try offset(args))
                .merging(["start": AppleData.iso(start), "end": AppleData.iso(end)]) { $1 }
        case "create_reminder": return try await data.createReminder(args)
        case "update_reminder": return try await data.updateReminder(args)
        case "delete_reminder": return try await data.deleteReminder(args)
        case "create_event": return try await data.createEvent(args)
        case "update_event": return try await data.updateEvent(args)
        case "delete_event": return try await data.deleteEvent(args)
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

    /// `count` = items in this response, `total` = all matches; `truncated` tells the client more exist.
    private static func page(_ result: (items: [[String: Any]], total: Int), key: String, offset: Int) -> [String: Any] {
        var out: [String: Any] = [
            "count": result.items.count,
            "total": result.total,
            "offset": offset,
            "truncated": offset + result.items.count < result.total,
            key: result.items,
        ]
        if offset + result.items.count < result.total {
            out["nextOffset"] = offset + result.items.count
            out["hint"] = "More results exist. Narrow the query (date range, list, search) or call again with offset=\(offset + result.items.count)."
        }
        return out
    }

    private static func offset(_ args: [String: Any]) throws -> Int {
        guard let value = args["offset"], !(value is NSNull) else { return 0 }
        guard let n = (value as? NSNumber)?.intValue, n >= 0 else { throw ToolError("offset must be a non-negative integer") }
        return n
    }

    private static func limit(_ args: [String: Any], default def: Int, max: Int) throws -> Int {
        guard let value = args["limit"], !(value is NSNull) else { return def }
        guard let n = (value as? NSNumber)?.intValue, n >= 1 else { throw ToolError("limit must be a positive integer") }
        return min(n, max)
    }
}
