import AppKit
import EventKit
import Foundation

struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Read-only access to Calendar and Reminders via EventKit.
final class AppleData {
    private let store = EKEventStore()

    // MARK: Access

    func accessStatus(_ type: EKEntityType) -> String {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return "granted"
        case .writeOnly: return "write-only (full access required)"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not determined"
        @unknown default: return "unknown"
        }
    }

    /// Requests access if not yet determined. Returns true when full access is available.
    @discardableResult
    func requestAccess(_ type: EKEntityType) async -> Bool {
        if EKEventStore.authorizationStatus(for: type) == .fullAccess { return true }
        guard EKEventStore.authorizationStatus(for: type) == .notDetermined else { return false }
        do {
            let granted = try await (type == .event
                ? store.requestFullAccessToEvents()
                : store.requestFullAccessToReminders())
            if granted { store.reset() }
            return granted
        } catch {
            FileHandle.standardError.write(Data("access request for \(type == .event ? "Calendars" : "Reminders") failed: \(error.localizedDescription)\n".utf8))
            return false
        }
    }

    private func ensureAccess(_ type: EKEntityType) async throws {
        if await requestAccess(type) { return }
        let name = type == .event ? "Calendars" : "Reminders"
        throw ToolError("No full access to \(name) (status: \(accessStatus(type))). Grant it in System Settings → Privacy & Security → \(name) for the app running apple-mcp, then restart the server.")
    }

    // MARK: Calendars & lists

    func calendars(for type: EKEntityType) async throws -> [[String: Any]] {
        try await ensureAccess(type)
        return store.calendars(for: type)
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            .map(Self.calendarInfo)
    }

    /// Resolves calendar names or identifiers; nil means "all".
    private func resolveCalendars(_ refs: [String]?, type: EKEntityType) throws -> [EKCalendar]? {
        guard let refs, !refs.isEmpty else { return nil }
        let all = store.calendars(for: type)
        return try refs.map { ref in
            if let cal = all.first(where: { $0.calendarIdentifier == ref })
                ?? all.first(where: { $0.title.caseInsensitiveCompare(ref) == .orderedSame }) {
                return cal
            }
            let kind = type == .event ? "calendar" : "reminder list"
            throw ToolError("Unknown \(kind) '\(ref)'. Available: \(all.map(\.title).joined(separator: ", "))")
        }
    }

    // MARK: Reminders

    func reminders(lists: [String]?, status: String, dueAfter: Date?, dueBefore: Date?, search: String?, limit: Int) async throws -> [[String: Any]] {
        try await ensureAccess(.reminder)
        let calendars = try resolveCalendars(lists, type: .reminder)

        let predicate: NSPredicate
        switch status {
        case "incomplete": predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)
        case "completed": predicate = store.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: calendars)
        case "all": predicate = store.predicateForReminders(in: calendars)
        default: throw ToolError("status must be one of: incomplete, completed, all")
        }

        let items: [[String: Any]] = await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { reminders in
                var rows: [(due: Date?, title: String, info: [String: Any])] = []
                for r in reminders ?? [] {
                    let due = r.dueDateComponents.flatMap(Self.date(from:))
                    if dueAfter != nil || dueBefore != nil {
                        guard let due else { continue }
                        if let dueAfter, due < dueAfter { continue }
                        if let dueBefore, due >= dueBefore { continue }
                    }
                    if let search, !search.isEmpty {
                        let hay = (r.title ?? "") + "\n" + (r.notes ?? "")
                        if hay.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) == nil { continue }
                    }
                    rows.append((due, r.title ?? "", Self.reminderInfo(r)))
                }
                rows.sort { a, b in
                    switch (a.due, b.due) {
                    case let (x?, y?) where x != y: return x < y
                    case (_?, nil): return true
                    case (nil, _?): return false
                    default: return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
                    }
                }
                cont.resume(returning: rows.prefix(limit).map(\.info))
            }
        }
        return items
    }

    // MARK: Events

    func events(start: Date, end: Date, calendars refs: [String]?, search: String?, limit: Int) async throws -> [[String: Any]] {
        try await ensureAccess(.event)
        guard end > start else { throw ToolError("end must be after start") }
        guard end.timeIntervalSince(start) <= 4 * 365 * 86400 else { throw ToolError("Range may span at most 4 years") }
        let calendars = try resolveCalendars(refs, type: .event)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
        var events = store.events(matching: predicate)
        if let search, !search.isEmpty {
            events = events.filter { e in
                let hay = [e.title, e.location, e.notes].compactMap { $0 }.joined(separator: "\n")
                return hay.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
        events.sort { $0.startDate == $1.startDate ? ($0.title ?? "") < ($1.title ?? "") : $0.startDate < $1.startDate }
        return events.prefix(limit).map(Self.eventInfo)
    }

    // MARK: Serialization

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f
    }()

    static func iso(_ date: Date?) -> Any {
        guard let date else { return NSNull() }
        return isoFormatter.string(from: date)
    }

    private static func date(from components: DateComponents) -> Date? {
        var c = components
        if c.calendar == nil { c.calendar = Calendar.current }
        return c.date
    }

    private static func hex(_ color: CGColor?) -> Any {
        guard let color, let ns = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return NSNull() }
        return String(format: "#%02X%02X%02X", Int(ns.redComponent * 255), Int(ns.greenComponent * 255), Int(ns.blueComponent * 255))
    }

    private static func calendarInfo(_ c: EKCalendar) -> [String: Any] {
        [
            "id": c.calendarIdentifier,
            "title": c.title,
            "source": c.source?.title ?? NSNull(),
            "color": hex(c.cgColor),
            "readOnly": !c.allowsContentModifications,
        ]
    }

    private static func reminderInfo(_ r: EKReminder) -> [String: Any] {
        var due: Any = NSNull()
        var dueAllDay = false
        if let comps = r.dueDateComponents, let date = date(from: comps) {
            if comps.hour == nil {
                dueAllDay = true
                due = String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
            } else {
                due = iso(date)
            }
        }
        let priority: String
        switch r.priority {
        case 1...4: priority = "high"
        case 5: priority = "medium"
        case 6...9: priority = "low"
        default: priority = "none"
        }
        return [
            "id": r.calendarItemIdentifier,
            "title": r.title ?? "",
            "notes": r.notes ?? NSNull(),
            "list": r.calendar?.title ?? NSNull(),
            "listId": r.calendar?.calendarIdentifier ?? NSNull(),
            "completed": r.isCompleted,
            "completedAt": iso(r.completionDate),
            "due": due,
            "dueAllDay": dueAllDay,
            "priority": priority,
            "url": r.url?.absoluteString ?? NSNull(),
            "recurring": r.hasRecurrenceRules,
            "createdAt": iso(r.creationDate),
            "modifiedAt": iso(r.lastModifiedDate),
        ]
    }

    private static func eventInfo(_ e: EKEvent) -> [String: Any] {
        let status: String
        switch e.status {
        case .confirmed: status = "confirmed"
        case .tentative: status = "tentative"
        case .canceled: status = "canceled"
        default: status = "none"
        }
        let attendees: [[String: Any]] = (e.attendees ?? []).map { p in
            [
                "name": p.name ?? NSNull(),
                "email": Self.email(p),
                "status": Self.participantStatus(p.participantStatus),
                "isCurrentUser": p.isCurrentUser,
            ]
        }
        var info: [String: Any] = [
            "id": e.eventIdentifier ?? e.calendarItemIdentifier,
            "title": e.title ?? "",
            "start": e.isAllDay ? dayString(e.startDate) : iso(e.startDate),
            "end": e.isAllDay ? dayString(e.endDate) : iso(e.endDate),
            "allDay": e.isAllDay,
            "calendar": e.calendar?.title ?? NSNull(),
            "calendarId": e.calendar?.calendarIdentifier ?? NSNull(),
            "location": e.location ?? NSNull(),
            "notes": e.notes ?? NSNull(),
            "url": e.url?.absoluteString ?? NSNull(),
            "status": status,
            "recurring": e.hasRecurrenceRules,
            "attendees": attendees,
        ]
        if let organizer = e.organizer {
            info["organizer"] = ["name": organizer.name ?? NSNull(), "email": email(organizer)]
        }
        return info
    }

    private static func dayString(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func email(_ p: EKParticipant) -> Any {
        let s = p.url.absoluteString
        return s.lowercased().hasPrefix("mailto:") ? String(s.dropFirst(7)) : NSNull()
    }

    private static func participantStatus(_ s: EKParticipantStatus) -> String {
        switch s {
        case .accepted: return "accepted"
        case .declined: return "declined"
        case .tentative: return "tentative"
        case .pending: return "pending"
        case .delegated: return "delegated"
        default: return "unknown"
        }
    }
}

enum DateInput {
    /// Accepts RFC 3339 timestamps, local "YYYY-MM-DDTHH:mm[:ss]" or a date "YYYY-MM-DD" (local midnight).
    static func parse(_ value: String, field: String) throws -> Date {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: value) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: value) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        for pattern in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            f.dateFormat = pattern
            if let d = f.date(from: value) { return d }
        }
        throw ToolError("Invalid \(field) '\(value)'. Use ISO 8601, e.g. 2026-11-29 or 2026-11-29T09:00:00+01:00")
    }
}
