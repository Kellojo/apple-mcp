import Foundation

/// In-memory usage counters, served at GET /stats for the menu bar app. Reset on restart.
final class Stats {
    static let shared = Stats()

    private let lock = NSLock()
    private let startedAt = Date()
    private var requests = 0
    private var unauthorized = 0
    private var toolCalls: [String: Int] = [:]
    private var toolErrors = 0
    private var lastRequestAt: Date?
    private var lastTool: String?
    private var clients: [String: (count: Int, lastSeen: Date)] = [:]
    /// Requests per minute for the last 60 minutes, keyed by minute since epoch.
    private var perMinute: [Int: Int] = [:]

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    func recordRequest(client: String) {
        let now = Date()
        let minute = Int(now.timeIntervalSince1970 / 60)
        locked {
            requests += 1
            lastRequestAt = now
            perMinute[minute, default: 0] += 1
            perMinute = perMinute.filter { $0.key > minute - 60 }
            clients[client] = ((clients[client]?.count ?? 0) + 1, now)
        }
    }

    func recordUnauthorized() { locked { unauthorized += 1 } }

    func recordToolCall(_ name: String, ok: Bool) {
        locked {
            toolCalls[name, default: 0] += 1
            lastTool = name
            if !ok { toolErrors += 1 }
        }
    }

    func snapshot(extra: [String: Any]) -> [String: Any] {
        let now = Date()
        let minute = Int(now.timeIntervalSince1970 / 60)
        var out: [String: Any] = locked {
            [
                "startedAt": AppleData.iso(startedAt),
                "uptimeSeconds": Int(now.timeIntervalSince(startedAt)),
                "requests": requests,
                "unauthorized": unauthorized,
                "toolCalls": toolCalls,
                "toolCallsTotal": toolCalls.values.reduce(0, +),
                "toolErrors": toolErrors,
                "lastRequestAt": AppleData.iso(lastRequestAt),
                "lastTool": lastTool ?? NSNull(),
                "clients": clients
                    .sorted { $0.value.lastSeen > $1.value.lastSeen }
                    .prefix(5)
                    .map { ["name": $0.key, "requests": $0.value.count, "lastSeen": AppleData.iso($0.value.lastSeen)] as [String: Any] },
                // Oldest first; the last entry is the current minute.
                "requestsPerMinute": (0..<60).map { perMinute[minute - 59 + $0] ?? 0 },
            ]
        }
        out.merge(extra) { $1 }
        return out
    }
}
