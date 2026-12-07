import AppKit
import Security
import Foundation

struct ServerStats: Decodable {
    struct Client: Decodable, Identifiable {
        let name: String
        let requests: Int
        let lastSeen: String
        var id: String { name }
    }

    let version: String
    let pid: Int
    let host: String
    let port: Int
    let readOnly: Bool
    let uptimeSeconds: Int
    let requests: Int
    let unauthorized: Int
    let toolCalls: [String: Int]
    let toolCallsTotal: Int
    let toolErrors: Int
    let lastRequestAt: String?
    let lastTool: String?
    let clients: [Client]
    let requestsPerMinute: [Int]
    let permissions: [String: String]
}

/// Controls the server's launchd agent and polls its /stats endpoint.
@MainActor
final class ServerModel: ObservableObject {
    enum State: Equatable {
        case running, starting, stopping, stopped, notInstalled
    }

    static let label = "local.apple-mcp"

    @Published private(set) var state: State = .stopped
    @Published private(set) var stats: ServerStats?
    @Published private(set) var remoteURL: String?
    @Published private(set) var lastError: String?
    /// Bumped when the agent's plist changes, so views re-read `endpoint`.
    @Published private(set) var configRevision = 0

    private let home = FileManager.default.homeDirectoryForCurrentUser
    private var plistURL: URL { home.appendingPathComponent("Library/LaunchAgents/\(Self.label).plist") }
    private var tokenURL: URL { home.appendingPathComponent("Library/Application Support/apple-mcp/token") }
    var logURL: URL { home.appendingPathComponent("Library/Logs/apple-mcp.log") }
    private var domain: String { "gui/\(getuid())" }
    private var timer: Timer?
    private var remoteTimer: Timer?
    /// Short-lived confirmation shown in the panel (e.g. after rotating the token).
    @Published private(set) var notice: String?

    var isOn: Bool { state == .running || state == .starting }
    var busy: Bool { state == .starting || state == .stopping }

    /// Host and port the agent is configured with (read from its launchd plist).
    var endpoint: (host: String, port: Int) {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let args = plist["ProgramArguments"] as? [String] else { return ("127.0.0.1", 3030) }
        func value(after flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.index(after: $0) < args.endIndex ? args[args.index(after: $0)] : nil }
        }
        return (value(after: "--host") ?? "127.0.0.1", Int(value(after: "--port") ?? "") ?? 3030)
    }

    var localURL: String {
        let e = endpoint
        let host = (e.host == "0.0.0.0" || e.host == "::") ? "127.0.0.1" : e.host
        return "http://\(host):\(e.port)/mcp"
    }

    /// The server listens on all interfaces (LAN + tailnet IP, plain HTTP) instead of only 127.0.0.1.
    var lanEnabled: Bool { ["0.0.0.0", "::"].contains(endpoint.host) }

    /// Plain-HTTP URL on this Mac's LAN address, when local network access is on.
    var lanURL: String? {
        guard lanEnabled, let ip = Self.lanIPv4() else { return nil }
        return "http://\(ip):\(endpoint.port)/mcp"
    }

    /// First private IPv4 on an active, non-loopback interface (skips Tailscale's 100.64/10 and link-local).
    nonisolated static func lanIPv4() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var candidates: [(name: String, ip: String)] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            let flags = Int32(ifa.ifa_flags)
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let octets = ip.split(separator: ".").compactMap { Int($0) }
            guard octets.count == 4, !(octets[0] == 100 && (64...127).contains(octets[1])), !(octets[0] == 169 && octets[1] == 254) else { continue }
            candidates.append((String(cString: ifa.ifa_name), ip))
        }
        return (candidates.first { $0.name == "en0" } ?? candidates.first)?.ip
    }

    var token: String? {
        (try? String(contentsOf: tokenURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init() {
        Task { await refresh() }
        Task { await loadRemoteURL() }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        remoteTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.loadRemoteURL() }
        }
    }

    // MARK: Polling

    func refresh() async {
        if let stats = await fetchStats() {
            self.stats = stats
            if state != .stopping { state = .running }
            return
        }
        stats = nil
        guard FileManager.default.fileExists(atPath: plistURL.path) else { state = .notInstalled; return }
        let loaded = await Self.run("/bin/launchctl", ["print", "\(domain)/\(Self.label)"]).status == 0
        switch state {
        case .starting where loaded: break  // still booting
        case .stopping where loaded: break
        default: state = loaded ? .starting : .stopped
        }
    }

    private func fetchStats() async -> ServerStats? {
        guard let token, let url = URL(string: localURL.replacingOccurrences(of: "/mcp", with: "/stats")) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 2)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(ServerStats.self, from: data)
    }

    /// Finds a `tailscale serve` HTTPS proxy pointing at our port.
    func loadRemoteURL() async {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        guard let cli = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        let out = await Self.run(cli, ["serve", "status", "--json"])
        guard out.status == 0,
              let json = try? JSONSerialization.jsonObject(with: Data(out.output.utf8)) as? [String: Any],
              let web = json["Web"] as? [String: Any] else { remoteURL = nil; return }
        let port = endpoint.port
        for (hostPort, config) in web {
            let handlers = (config as? [String: Any])?["Handlers"] as? [String: Any] ?? [:]
            for (path, handler) in handlers {
                guard let proxy = (handler as? [String: Any])?["Proxy"] as? String, proxy.hasSuffix(":\(port)") else { continue }
                let host = hostPort.hasSuffix(":443") ? String(hostPort.dropLast(4)) : hostPort
                let prefix = path == "/" ? "" : path.hasSuffix("/") ? String(path.dropLast()) : path
                remoteURL = "https://\(host)\(prefix)/mcp"
                return
            }
        }
        remoteURL = nil
    }

    // MARK: Control

    /// Turning off also disables the agent, so it stays off after login/reboot until turned on again.
    func setOn(_ on: Bool) {
        lastError = nil
        state = on ? .starting : .stopping
        let target = "\(domain)/\(Self.label)"
        Task {
            if on {
                _ = await Self.run("/bin/launchctl", ["enable", target])
                let boot = await Self.run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
                // Status 5/37 = already loaded; anything else is a real failure.
                if boot.status != 0, ![5, 37].contains(boot.status) {
                    lastError = boot.output.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                _ = await Self.run("/bin/launchctl", ["kickstart", target])
            } else {
                _ = await Self.run("/bin/launchctl", ["disable", target])
                _ = await Self.run("/bin/launchctl", ["bootout", target])
                state = .stopped
                stats = nil
            }
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(400))
                await refresh()
                if (on && state == .running) || (!on && state == .stopped) { break }
            }
            if on, state != .running, lastError == nil {
                lastError = "Server did not come up; see the log."
            }
        }
    }

    // MARK: Sources (Calendar, Reminders, Maps, Mail)

    enum Source: String, CaseIterable, Identifiable {
        case calendar, reminders, maps, mail
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var symbol: String {
            switch self {
            case .calendar: return "calendar"
            case .reminders: return "checklist"
            case .maps: return "map"
            case .mail: return "envelope"
            }
        }
    }

    private var agentArgs: [String] {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
        return plist["ProgramArguments"] as? [String] ?? []
    }

    /// On unless switched off: Calendar/Reminders/Maps by --no-…; Mail needs a --mail flag and no --no-mail.
    func isEnabled(_ source: Source) -> Bool {
        let args = agentArgs
        switch source {
        case .calendar: return !args.contains("--no-calendar")
        case .reminders: return !args.contains("--no-reminders")
        case .maps: return !args.contains("--no-maps")
        case .mail:
            let wanted = args.contains { ["--mail", "--mail-write", "--mail-codes", "--mail-accounts"].contains($0) }
            return wanted && !args.contains("--no-mail")
        }
    }

    /// Rewrites the agent's flags for one source and restarts it if it is running.
    func setEnabled(_ source: Source, _ on: Bool) {
        var args = agentArgs
        guard !args.isEmpty else { lastError = "Could not read \(plistURL.path)"; return }
        func set(_ flag: String, present: Bool) {
            args.removeAll { $0 == flag }
            if present { args.append(flag) }
        }
        switch source {
        case .calendar: set("--no-calendar", present: !on)
        case .reminders: set("--no-reminders", present: !on)
        case .maps: set("--no-maps", present: !on)
        case .mail:
            // --no-mail keeps --mail-accounts / --mail-write / --mail-codes for when it's switched back on.
            set("--no-mail", present: !on)
            if on && !args.contains(where: { ["--mail", "--mail-write", "--mail-codes", "--mail-accounts"].contains($0) }) {
                args.append("--mail")
            }
        }
        writeArgs(args)
    }

    private func writeArgs(_ args: [String]) {
        guard let data = try? Data(contentsOf: plistURL),
              var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            lastError = "Could not read \(plistURL.path)"
            return
        }
        plist["ProgramArguments"] = args
        do {
            let out = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try out.write(to: plistURL, options: .atomic)
        } catch {
            lastError = "Could not write \(plistURL.path): \(error.localizedDescription)"
            return
        }
        configRevision += 1
        restartIfRunning()
    }

    /// Switches between "this Mac + tailnet only" (127.0.0.1) and "also the local network" (0.0.0.0)
    /// by rewriting the agent's --host and restarting it if it is running.
    func setLAN(_ on: Bool) {
        guard let data = try? Data(contentsOf: plistURL),
              var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var args = plist["ProgramArguments"] as? [String] else {
            lastError = "Could not read \(plistURL.path)"
            return
        }
        let host = on ? "0.0.0.0" : "127.0.0.1"
        if let i = args.firstIndex(of: "--host"), args.index(after: i) < args.endIndex {
            args[args.index(after: i)] = host
        } else {
            args.insert(contentsOf: ["--host", host], at: 1)
        }
        plist["ProgramArguments"] = args
        do {
            let out = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try out.write(to: plistURL, options: .atomic)
        } catch {
            lastError = "Could not write \(plistURL.path): \(error.localizedDescription)"
            return
        }
        configRevision += 1
        restartIfRunning()  // when off, it takes effect the next time it is switched on
    }

    /// Restarts the agent so it re-reads its plist and token. No-op while the server is off.
    private func restartIfRunning() {
        guard isOn else { return }
        lastError = nil
        state = .starting
        let target = "\(domain)/\(Self.label)"
        Task {
            _ = await Self.run("/bin/launchctl", ["bootout", target])
            _ = await Self.run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
            _ = await Self.run("/bin/launchctl", ["kickstart", target])
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(400))
                await refresh()
                if state == .running { break }
            }
            if state != .running { lastError = "Server did not come back up; see the log." }
        }
    }

    /// Replaces the bearer token with a new random one (same format as the server generates),
    /// restarts the server so it takes effect, and copies the new token to the clipboard.
    func rotateToken() {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            lastError = "Could not generate a new token."
            return
        }
        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let fm = FileManager.default
        let tmp = tokenURL.deletingLastPathComponent().appendingPathComponent(".token.new")
        guard fm.createFile(atPath: tmp.path, contents: Data((token + "\n").utf8), attributes: [.posixPermissions: 0o600]) else {
            lastError = "Could not write \(tmp.path)"
            return
        }
        do {
            _ = try fm.replaceItemAt(tokenURL, withItemAt: tmp)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        } catch {
            try? fm.removeItem(at: tmp)
            lastError = "Could not replace the token: \(error.localizedDescription)"
            return
        }
        copy(token)
        configRevision += 1
        showNotice("New token copied to the clipboard. Update your MCP clients.")
        restartIfRunning()
    }

    private func showNotice(_ text: String) {
        notice = text
        Task {
            try? await Task.sleep(for: .seconds(8))
            if notice == text { notice = nil }
        }
    }

    // MARK: Helpers

    nonisolated static func run(_ path: String, _ args: [String]) async -> (status: Int32, output: String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = env["HOME"] ?? NSHomeDirectory()
            env["USER"] = env["USER"] ?? NSUserName()
            env["PATH"] = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
            // The Tailscale CLI (the app bundle's binary) only acts as a CLI when started from a shell;
            // without SHLVL it tries to launch the Tailscale GUI and fails ("CLIError error 3").
            env["SHLVL"] = env["SHLVL"] ?? "1"
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            p.terminationHandler = { proc in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                cont.resume(returning: (proc.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
            do { try p.run() } catch { cont.resume(returning: (-1, "\(error)")) }
        }
    }

    func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}
