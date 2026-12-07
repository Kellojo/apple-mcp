import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)  // menu bar only, no Dock icon
    }
}

@main
struct AppleMCPBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = ServerModel()

    var body: some Scene {
        MenuBarExtra {
            PanelView().environmentObject(model)
        } label: {
            Image(nsImage: Logo.menuBar(running: model.state == .running))
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Panel

struct PanelView: View {
    @EnvironmentObject private var model: ServerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if model.state != .notInstalled {
                EndpointCard(remote: model.remoteURL, local: model.localURL)
                NetworkRow()
                SourcesRow()
            }
            if let notice = model.notice {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch model.state {
            case .running:
                if let stats = model.stats { StatsView(stats: stats) }
            case .notInstalled:
                EmptyState(symbol: "shippingbox", title: "Not installed",
                           message: "Run ./install.sh in the apple-mcp repo to set up the server.")
            case .stopped:
                EmptyState(symbol: "pause.circle", title: "Server is off",
                           message: "MCP clients can't reach your calendars or reminders.")
            case .starting:
                EmptyState(symbol: nil, title: "Starting…", message: "Waiting for the server to respond.")
            case .stopping:
                EmptyState(symbol: nil, title: "Stopping…", message: nil)
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
        .background(WindowFitter())
        .task { await model.loadRemoteURL() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: Logo.color)
                .resizable()
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("apple-mcp").font(.headline)
                StatusLine(state: model.state, stats: model.stats)
            }
            Spacer()
            Toggle("Server", isOn: Binding(get: { model.isOn }, set: { model.setOn($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(model.busy || model.state == .notInstalled)
                .help(model.isOn ? "Stop the server (stays off after restart)" : "Start the server")
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.state != .notInstalled { copyRow }
            VStack(spacing: 0) {
                if model.state != .notInstalled {
                    MenuRow(title: "Rotate Token…", symbol: "arrow.triangle.2.circlepath") { confirmRotate() }
                }
                MenuRow(title: "Open Log", symbol: "doc.text") { NSWorkspace.shared.open(model.logURL) }
                MenuRow(title: "Quit apple-mcp", symbol: "power") { NSApp.terminate(nil) }
            }
        }
    }

    /// Asks before rotating: every MCP client using the old token stops working until it's updated.
    private func confirmRotate() {
        let alert = NSAlert()
        alert.messageText = "Rotate the bearer token?"
        alert.informativeText = "apple-mcp gets a new token and restarts. Every MCP client using the current token (e.g. your NAS app or Claude) is rejected until you give it the new one. The new token is copied to the clipboard."
        alert.alertStyle = .warning
        alert.icon = Logo.color
        alert.addButton(withTitle: "Rotate Token")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            model.rotateToken()
        }
    }

    private var copyRow: some View {
            HStack(spacing: 6) {
                Text("Copy").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.trailing, 2)
                // The endpoint card above copies the Tailscale URL (or the local one when there is none).
                if model.remoteURL != nil {
                    CopyButton(title: "Local URL", symbol: "link", value: model.localURL)
                }
                if let token = model.token {
                    CopyButton(title: "Token", symbol: "key", value: token)
                }
            }
    }
}

/// "Local network" switch: off = reachable only from this Mac and (via `tailscale serve`) your tailnet.
struct NetworkRow: View {
    @EnvironmentObject private var model: ServerModel
    @State private var copied = false

    private var lanAddress: String {
        model.lanURL.map { $0.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "/mcp", with: "") } ?? "all interfaces"
    }

    var body: some View {
        let _ = model.configRevision
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: model.lanEnabled ? "wifi" : "lock.shield")
                .frame(width: 18)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Local network").font(.callout)
                if model.lanEnabled {
                    Text("\(lanAddress) · HTTP")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .lineLimit(1)
                        .help("Plain HTTP (unencrypted) on your local network; the bearer token is still required")
                } else {
                    Text("Off: only this Mac and your tailnet").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)
            if let lan = model.lanURL {
                Button { copyWithFeedback(lan, $copied) } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(copied ? Color.green : Color.accentColor)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Copy \(lan)")
                .accessibilityLabel(copied ? "Copied" : "Copy local network URL")
            }
            Toggle("Local network", isOn: Binding(get: { model.lanEnabled }, set: { model.setLAN($0) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .disabled(model.busy)
                .help(model.lanEnabled
                      ? "Stop accepting connections from your local network (plain HTTP)"
                      : "Also accept connections from your local network over plain HTTP; the bearer token is still required")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// One switch per data source; each change restarts the server with the new set of tools.
struct SourcesRow: View {
    @EnvironmentObject private var model: ServerModel
    private let columns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]

    var body: some View {
        let _ = model.configRevision
        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(ServerModel.Source.allCases) { source in
                let on = model.isEnabled(source)
                HStack(spacing: 6) {
                    Image(systemName: source.symbol)
                        .frame(width: 16)
                        .foregroundStyle(on ? Color.accentColor : Color.secondary)
                    Text(source.title).font(.callout).foregroundStyle(on ? .primary : .secondary)
                    Spacer(minLength: 4)
                    Toggle(source.title, isOn: Binding(get: { on }, set: { model.setEnabled(source, $0) }))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .disabled(model.busy)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                .help(on ? "\(source.title) tools are on. Turning them off restarts the server."
                         : "\(source.title) tools are off. Turning them on restarts the server.")
            }
        }
    }
}

struct StatusLine: View {
    let state: ServerModel.State
    let stats: ServerStats?

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch state {
        case .running: return .green
        case .starting, .stopping: return .yellow
        case .stopped, .notInstalled: return .secondary
        }
    }

    private var text: String {
        switch state {
        case .running:
            guard let s = stats else { return "Running" }
            return "Running · up \(Format.duration(s.uptimeSeconds)) · v\(s.version)\(s.readOnly ? " · read-only" : "")"
        case .starting: return "Starting"
        case .stopping: return "Stopping"
        case .stopped: return "Stopped"
        case .notInstalled: return "Not installed"
        }
    }
}

/// Centered placeholder for the non-running states.
struct EmptyState: View {
    let symbol: String?
    let title: String
    let message: String?

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(height: 30)
            Text(title).font(.callout.weight(.semibold))
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Stats

struct StatsView: View {
    let stats: ServerStats

    var body: some View {
        let errors = stats.toolErrors + stats.unauthorized
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Tile(value: Format.compact(stats.requests), label: "Requests")
                Tile(value: Format.compact(stats.toolCallsTotal), label: "Tool calls")
                Tile(value: Format.compact(errors), label: "Errors", tint: errors > 0 ? .orange : nil,
                     help: "\(stats.toolErrors) failed tool calls, \(stats.unauthorized) rejected (bad token)")
                Tile(value: Format.agoShort(stats.lastRequestAt) ?? "–", unit: stats.lastRequestAt == nil ? nil : "ago",
                     label: "Last call")
            }

            Sparkline(values: stats.requestsPerMinute)

            if !stats.toolCalls.isEmpty {
                Section(title: "Top tools") {
                    ForEach(stats.toolCalls.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(4), id: \.key) { name, count in
                        KeyValueRow(key: name, value: "\(count)", monospacedKey: true)
                    }
                }
            }

            if !stats.clients.isEmpty {
                Section(title: "Clients") {
                    ForEach(stats.clients.prefix(3)) { c in
                        KeyValueRow(key: c.name, value: "\(c.requests) · \(Format.ago(c.lastSeen) ?? "")")
                    }
                }
            }

            PermissionsRow(permissions: stats.permissions)
        }
    }
}

struct Tile: View {
    let value: String
    var unit: String? = nil
    let label: String
    var tint: Color? = nil
    var help: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .foregroundStyle(tint ?? .primary)
                if let unit {
                    Text(unit).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .help(help ?? "")
        .accessibilityElement(children: .combine)
    }
}

/// Requests per minute over the last hour. Single series: one accent color, no legend; hover a bar for its value.
struct Sparkline: View {
    let values: [Int]
    @State private var hovered: Int?

    var body: some View {
        let peak = values.max() ?? 0
        let total = values.reduce(0, +)
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text("Last hour").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Text(caption(peak: peak, total: total)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            GeometryReader { geo in
                let slot = geo.size.width / CGFloat(max(values.count, 1))
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(values.indices, id: \.self) { i in
                        let v = values[i]
                        let h = v == 0 ? 0 : max(3, geo.size.height * CGFloat(v) / CGFloat(max(peak, 1)))
                        ZStack(alignment: .bottom) {
                            Color.clear
                            UnevenRoundedRectangle(topLeadingRadius: 1.5, topTrailingRadius: 1.5)
                                .fill(Color.accentColor.opacity(hovered == nil || hovered == i ? 1 : 0.4))
                                .frame(width: max(1, slot - 1.5), height: h)
                        }
                        .frame(width: slot)
                        .contentShape(Rectangle())
                        .onHover { inside in
                            if inside { hovered = i } else if hovered == i { hovered = nil }
                        }
                    }
                }
            }
            .frame(height: total == 0 ? 0 : 34)  // idle: header line only
            .overlay(alignment: .bottom) {
                Rectangle().fill(.separator).frame(height: 1).opacity(total == 0 ? 0 : 1)
            }

        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Requests per minute, last 60 minutes: \(total) total, peak \(peak)")
    }

    private func caption(peak: Int, total: Int) -> String {
        if let i = hovered {
            let minutesAgo = values.count - 1 - i
            let time = Date().addingTimeInterval(TimeInterval(-60 * minutesAgo))
            let n = values[i]
            return "\(time.formatted(date: .omitted, time: .shortened)) · \(n) request\(n == 1 ? "" : "s")"
        }
        return total == 0 ? "No requests" : "\(total) request\(total == 1 ? "" : "s") · peak \(peak)/min"
    }
}

struct Section<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
    }
}

struct KeyValueRow: View {
    let key: String
    let value: String
    var monospacedKey = false

    var body: some View {
        HStack {
            Text(key)
                .font(monospacedKey ? .system(size: 11, design: .monospaced) : .callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(value).font(.callout).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

/// Calendar and Reminders access on one line; a missing grant also spells out its status.
struct PermissionsRow: View {
    let permissions: [String: String]

    var body: some View {
        HStack(spacing: 12) {
            Text("Access").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            badge("Calendars", permissions["calendars"] ?? "unknown")
            badge("Reminders", permissions["reminders"] ?? "unknown")
        }
    }

    private func badge(_ name: String, _ status: String) -> some View {
        let ok = status == "granted"
        return Label {
            Text(ok ? name : "\(name) \(status)")
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? Color.green : Color.orange)
        }
        .font(.caption)
        .foregroundStyle(ok ? Color.secondary : Color.orange)
        .help("\(name) access: \(status)")
        .accessibilityLabel("\(name) access \(status)")
    }
}

/// Copies to the pasteboard and flips `copied` on for a moment, for a brief "Copied" confirmation.
@MainActor
func copyWithFeedback(_ value: String, _ copied: Binding<Bool>) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
    withAnimation(.easeOut(duration: 0.15)) { copied.wrappedValue = true }
    Task {
        try? await Task.sleep(for: .seconds(1.4))
        withAnimation(.easeIn(duration: 0.2)) { copied.wrappedValue = false }
    }
}

/// The URL MCP clients connect to — the Tailscale URL when served, else the local one. One click copies it.
struct EndpointCard: View {
    let remote: String?
    let local: String
    @State private var copied = false
    @State private var hovering = false

    private var url: String { remote ?? local }
    private var display: String { url.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "") }

    var body: some View {
        Button { copyWithFeedback(url, $copied) } label: {
            HStack(spacing: 8) {
                Image(systemName: remote != nil ? "network" : "link")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(remote != nil ? "Tailscale URL" : "Local URL")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(display)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(copied ? Color.green : Color.accentColor)
                    .fixedSize()
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(hovering ? 0.1 : 0.05), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Copy \(url)")
        .accessibilityLabel(copied ? "Copied" : "Copy \(remote != nil ? "Tailscale" : "local") URL \(url)")
    }
}

/// Compact copy button that briefly confirms with a checkmark.
struct CopyButton: View {
    let title: String
    let symbol: String
    let value: String
    @State private var copied = false
    @State private var hovering = false

    var body: some View {
        Button { copyWithFeedback(value, $copied) } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                    .frame(width: 12)
                Text(copied ? "Copied" : title).font(.caption).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(hovering ? 0.12 : 0.06), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Copy \(title.lowercased()): \(title == "Token" ? "bearer token" : value)")
        .accessibilityLabel(copied ? "Copied" : "Copy \(title)")
    }
}

/// A full-width, menu-like button row with hover highlight.
struct MenuRow: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 18)
                Text(title)
            }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(hovering ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

enum Format {
    static func duration(_ seconds: Int) -> String {
        let d = seconds / 86400, h = seconds % 86400 / 3600, m = seconds % 3600 / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return "\(seconds)s"
    }

    /// 1284 → "1284", 12_400 → "12.4k", 1_200_000 → "1.2M" (keeps tiles one size).
    static func compact(_ n: Int) -> String {
        if n < 10_000 { return "\(n)" }
        if n < 1_000_000 { return String(format: n < 100_000 ? "%.1fk" : "%.0fk", Double(n) / 1000) }
        return String(format: "%.1fM", Double(n) / 1_000_000)
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func seconds(since isoString: String?) -> Int? {
        guard let isoString, let date = iso.date(from: isoString) else { return nil }
        return max(0, Int(Date().timeIntervalSince(date)))
    }

    /// "24s", "5m", "3h", "2d" — the tile shows "ago" as a separate unit.
    static func agoShort(_ isoString: String?) -> String? {
        guard let s = seconds(since: isoString) else { return nil }
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        return "\(s / 86400)d"
    }

    static func ago(_ isoString: String?) -> String? {
        guard let s = seconds(since: isoString) else { return nil }
        if s < 10 { return "now" }
        guard let short = agoShort(isoString) else { return nil }
        return "\(short) ago"
    }
}

// MARK: - Window sizing

/// MenuBarExtra's `.window` style grows its window with the content but never shrinks it, so when the
/// panel gets shorter (stats reset, chart collapses, a notice goes away) an empty band is left above it.
/// This keeps the window exactly as tall as the panel, with its top edge pinned below the menu bar.
struct WindowFitter: NSViewRepresentable {
    func makeNSView(context: Context) -> FittingView { FittingView() }
    func updateNSView(_ view: FittingView, context: Context) { view.scheduleFit() }

    final class FittingView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleFit()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleFit()
        }

        /// Deferred so it runs after SwiftUI's layout pass, not in the middle of it.
        func scheduleFit() {
            DispatchQueue.main.async { [weak self] in self?.fit() }
        }

        private func fit() {
            guard let window, bounds.height > 0 else { return }
            let content = window.contentRect(forFrameRect: window.frame)
            guard abs(content.height - bounds.height) > 0.5 else { return }
            var frame = window.frame
            let newHeight = frame.height - content.height + bounds.height
            frame.origin.y += frame.height - newHeight  // keep the top edge where it is
            frame.size.height = newHeight
            window.setFrame(frame, display: true, animate: false)
        }
    }
}
