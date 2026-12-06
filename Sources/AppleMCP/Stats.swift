import Foundation

/// Usage counters, served at GET /stats for the menu bar app.
/// Saved to disk so the history survives restarts (install, Local network switch, token rotation, reboot).
final class Stats {
    static let shared = Stats()

    private let lock = NSLock()
    private let startedAt = Date()
    private var data: Persisted
    private var saveScheduled = false
    private let saveQueue = DispatchQueue(label: "apple-mcp.stats")

    private struct Client: Codable {
        var count: Int
        var lastSeen: Date
    }

    private struct Persisted: Codable {
        var requests = 0
        var unauthorized = 0
        var toolCalls: [String: Int] = [:]
        var toolErrors = 0
        var lastRequestAt: Date?
        var lastTool: String?
        var clients: [String: Client] = [:]
        /// Requests per minute for the last 60 minutes, keyed by minute since epoch.
        var perMinute: [Int: Int] = [:]
    }

    static var file: URL { TokenStore.directory.appendingPathComponent("stats.json") }

    private init() {
        data = (try? Data(contentsOf: Self.file)).flatMap { try? Self.decoder.decode(Persisted.self, from: $0) } ?? Persisted()
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Runs a change under the lock and schedules a save (batched: at most one write every 2 s).
    private func mutate(_ body: (inout Persisted) -> Void) {
        lock.lock()
        body(&data)
        let schedule = !saveScheduled
        saveScheduled = true
        lock.unlock()
        if schedule { saveQueue.asyncAfter(deadline: .now() + 2) { self.save() } }
    }

    /// Writes the counters now. Also called on SIGTERM so nothing from the last seconds is lost.
    func save() {
        lock.lock()
        saveScheduled = false
        let snapshot = data
        lock.unlock()
        guard let json = try? Self.encoder.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: TokenStore.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try? json.write(to: Self.file, options: .atomic)) != nil {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
        }
    }

    func recordRequest(client: String) {
        let now = Date()
        let minute = Int(now.timeIntervalSince1970 / 60)
        mutate { d in
            d.requests += 1
            d.lastRequestAt = now
            d.perMinute[minute, default: 0] += 1
            d.perMinute = d.perMinute.filter { $0.key > minute - 60 }
            d.clients[client] = Client(count: (d.clients[client]?.count ?? 0) + 1, lastSeen: now)
            if d.clients.count > 50 {  // keep the file small: drop the clients seen longest ago
                for (name, _) in d.clients.sorted(by: { $0.value.lastSeen < $1.value.lastSeen }).prefix(d.clients.count - 50) {
                    d.clients[name] = nil
                }
            }
        }
    }

    func recordUnauthorized() { mutate { $0.unauthorized += 1 } }

    func recordToolCall(_ name: String, ok: Bool) {
        mutate { d in
            d.toolCalls[name, default: 0] += 1
            d.lastTool = name
            if !ok { d.toolErrors += 1 }
        }
    }

    func snapshot(extra: [String: Any]) -> [String: Any] {
        let now = Date()
        let minute = Int(now.timeIntervalSince1970 / 60)
        lock.lock()
        let d = data
        lock.unlock()
        var out: [String: Any] = [
            "startedAt": AppleData.iso(startedAt),
            "uptimeSeconds": Int(now.timeIntervalSince(startedAt)),
            "requests": d.requests,
            "unauthorized": d.unauthorized,
            "toolCalls": d.toolCalls,
            "toolCallsTotal": d.toolCalls.values.reduce(0, +),
            "toolErrors": d.toolErrors,
            "lastRequestAt": AppleData.iso(d.lastRequestAt),
            "lastTool": d.lastTool ?? NSNull(),
            "clients": d.clients
                .sorted { $0.value.lastSeen > $1.value.lastSeen }
                .prefix(5)
                .map { ["name": $0.key, "requests": $0.value.count, "lastSeen": AppleData.iso($0.value.lastSeen)] as [String: Any] },
            // Oldest first; the last entry is the current minute.
            "requestsPerMinute": (0..<60).map { d.perMinute[minute - 59 + $0] ?? 0 },
        ]
        out.merge(extra) { $1 }
        return out
    }
}
