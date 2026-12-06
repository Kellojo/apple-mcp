import AppKit
import EventKit
import Foundation

struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Access to Calendar and Reminders via EventKit.
final class AppleData {
    let store = EKEventStore()
    private let sharedMaps = Maps()
    /// nil when the server runs with --no-maps.
    var maps: Maps? { Tools.mapsEnabled ? sharedMaps : nil }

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

    /// Never prompts (the prompt is triggered at startup), so requests can't hang on an unanswered dialog.
    func ensureAccess(_ type: EKEntityType) async throws {
        let status = EKEventStore.authorizationStatus(for: type)
        if status == .fullAccess { return }
        let name = type == .event ? "Calendars" : "Reminders"
        if status == .notDetermined {
            throw ToolError("Waiting for \(name) permission: approve the macOS dialog for apple-mcp on the server Mac (or enable it in System Settings → Privacy & Security → \(name)), then retry.")
        }
        throw ToolError("No full access to \(name) (status: \(accessStatus(type))). Grant it in System Settings → Privacy & Security → \(name) for apple-mcp, then restart the server.")
    }

    // MARK: Calendars & lists

    func calendars(for type: EKEntityType) async throws -> [[String: Any]] {
        try await ensureAccess(type)
        store.refreshSourcesIfNecessary()  // pick up newly added accounts/subscriptions without a restart
        return store.calendars(for: type)
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            .map(Self.calendarInfo)
    }

    /// Resolves calendar names or identifiers; nil means "all".
    func resolveCalendars(_ refs: [String]?, type: EKEntityType) throws -> [EKCalendar]? {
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

    func reminders(lists: [String]?, status: String, dueAfter: Date?, dueBefore: Date?, search: String?, offset: Int, limit: Int) async throws -> (items: [[String: Any]], total: Int) {
        try await ensureAccess(.reminder)
        let calendars = try resolveCalendars(lists, type: .reminder)

        let predicate: NSPredicate
        switch status {
        case "incomplete": predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)
        case "completed": predicate = store.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: calendars)
        case "all": predicate = store.predicateForReminders(in: calendars)
        default: throw ToolError("status must be one of: incomplete, completed, all")
        }

        return await withCheckedContinuation { cont in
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
                cont.resume(returning: (rows.dropFirst(offset).prefix(limit).map(\.info), rows.count))
            }
        }
    }

    // MARK: Events

    func events(start: Date, end: Date, calendars refs: [String]?, search: String?, offset: Int, limit: Int) async throws -> (items: [[String: Any]], total: Int) {
        try await ensureAccess(.event)
        guard end > start else { throw ToolError("end must be after start") }
        guard end.timeIntervalSince(start) <= 4 * 365 * 86400 else { throw ToolError("Range may span at most 4 years") }
        store.refreshSourcesIfNecessary()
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
        return (events.dropFirst(offset).prefix(limit).map(Self.eventInfo), events.count)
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

    static func date(from components: DateComponents) -> Date? {
        var c = components
        if c.calendar == nil { c.calendar = Calendar.current }
        return c.date
    }

    private static func hex(_ color: CGColor?) -> Any {
        guard let color, let ns = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return NSNull() }
        return String(format: "#%02X%02X%02X", Int(ns.redComponent * 255), Int(ns.greenComponent * 255), Int(ns.blueComponent * 255))
    }

    private static func calendarType(_ t: EKCalendarType) -> String {
        switch t {
        case .local: return "local"
        case .calDAV: return "caldav"   // iCloud, Google, Fastmail, …
        case .exchange: return "exchange"
        case .subscription: return "subscription"   // webcal/ICS subscriptions
        case .birthday: return "birthdays"
        @unknown default: return "other"
        }
    }

    private static func calendarInfo(_ c: EKCalendar) -> [String: Any] {
        [
            "id": c.calendarIdentifier,
            "title": c.title,
            "source": c.source?.title ?? NSNull(),
            "color": hex(c.cgColor),
            "readOnly": !c.allowsContentModifications,
            "type": calendarType(c.type),
            "subscribed": c.type == .subscription,
        ]
    }

    static func reminderInfo(_ r: EKReminder) -> [String: Any] {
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
        var locationTrigger: Any = NSNull()
        if let alarm = r.alarms?.first(where: { $0.structuredLocation != nil }), let loc = alarm.structuredLocation {
            locationTrigger = [
                "place": loc.title ?? NSNull(),
                "on": alarm.proximity == .leave ? "leave" : "arrive",
                "latitude": loc.geoLocation.map { Maps.round($0.coordinate.latitude, 6) } ?? NSNull(),
                "longitude": loc.geoLocation.map { Maps.round($0.coordinate.longitude, 6) } ?? NSNull(),
                "radiusMeters": loc.radius > 0 ? loc.radius : NSNull(),
            ] as [String: Any]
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
            "locationTrigger": locationTrigger,
            "url": r.url?.absoluteString ?? NSNull(),
            "recurring": r.hasRecurrenceRules,
            "createdAt": iso(r.creationDate),
            "modifiedAt": iso(r.lastModifiedDate),
        ]
    }

    static func eventInfo(_ e: EKEvent) -> [String: Any] {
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
            "coordinates": e.structuredLocation?.geoLocation.map { ["latitude": Maps.round($0.coordinate.latitude, 6), "longitude": Maps.round($0.coordinate.longitude, 6)] } ?? NSNull(),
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

// MARK: - Writing

extension AppleData {
    private func writableCalendar(_ ref: String?, type: EKEntityType) throws -> EKCalendar {
        let cal: EKCalendar?
        if let ref, !ref.isEmpty {
            cal = try resolveCalendars([ref], type: type)?.first
        } else {
            cal = type == .event ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders()
        }
        guard let cal else { throw ToolError("No default \(type == .event ? "calendar" : "reminder list") set; pass one explicitly.") }
        guard cal.allowsContentModifications else { throw ToolError("'\(cal.title)' is read-only.") }
        return cal
    }

    private static func dueComponents(_ value: String) throws -> DateComponents {
        let date = try DateInput.parse(value, field: "due")
        let dateOnly = value.count == 10  // YYYY-MM-DD → all-day reminder
        return Calendar.current.dateComponents(dateOnly ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute], from: date)
    }

    private static func priorityValue(_ value: String) throws -> Int {
        switch value {
        case "high": return 1
        case "medium": return 5
        case "low": return 9
        case "none": return 0
        default: throw ToolError("priority must be one of: none, low, medium, high")
        }
    }

    private func reminder(id: String) throws -> EKReminder {
        guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { throw ToolError("No reminder with id '\(id)'") }
        return r
    }

    /// Removes date-based alarms but keeps location-based ones.
    private static func removeTimeAlarms(_ r: EKReminder) {
        r.alarms?.filter { $0.structuredLocation == nil }.forEach { r.removeAlarm($0) }
    }

    private static func setLocationAlarm(_ r: EKReminder, _ alarm: EKAlarm??) {
        guard let alarm else { return }
        r.alarms?.filter { $0.structuredLocation != nil }.forEach { r.removeAlarm($0) }
        if let alarm { r.addAlarm(alarm) }
    }

    /// Applies optional fields from `args`. Keys present with JSON null clear the value.
    private func applyReminder(_ r: EKReminder, _ args: [String: Any]) throws {
        if let title = args["title"] as? String { r.title = title }
        if args.keys.contains("notes") { r.notes = args["notes"] as? String }
        if args.keys.contains("url") { r.url = (args["url"] as? String).flatMap(URL.init(string:)) }
        if args.keys.contains("due") {
            if let due = args["due"] as? String {
                r.dueDateComponents = try Self.dueComponents(due)
                // Timed reminders need an alarm to actually notify.
                if r.dueDateComponents?.hour != nil, let date = r.dueDateComponents.flatMap(Self.date(from:)) {
                    Self.removeTimeAlarms(r)
                    r.addAlarm(EKAlarm(absoluteDate: date))
                }
            } else {
                r.dueDateComponents = nil
                Self.removeTimeAlarms(r)
            }
        }
        if let p = args["priority"] as? String { r.priority = try Self.priorityValue(p) }
        if let list = args["list"] as? String { r.calendar = try writableCalendar(list, type: .reminder) }
        if let done = args["completed"] as? Bool { r.isCompleted = done }
    }

    func createReminder(_ args: [String: Any]) async throws -> [String: Any] {
        try await ensureAccess(.reminder)
        guard let title = args["title"] as? String, !title.isEmpty else { throw ToolError("title is required") }
        let location = try await locationAlarm(args)
        let r = EKReminder(eventStore: store)
        r.calendar = try writableCalendar(args["list"] as? String, type: .reminder)
        try applyReminder(r, args.merging(["title": title]) { $1 })
        Self.setLocationAlarm(r, location)
        try store.save(r, commit: true)
        return Self.reminderInfo(r)
    }

    func updateReminder(_ args: [String: Any]) async throws -> [String: Any] {
        try await ensureAccess(.reminder)
        guard let id = args["id"] as? String else { throw ToolError("id is required") }
        let r = try reminder(id: id)
        let location = try await locationAlarm(args)
        try applyReminder(r, args)
        Self.setLocationAlarm(r, location)
        try store.save(r, commit: true)
        return Self.reminderInfo(r)
    }

    func deleteReminder(_ args: [String: Any]) async throws -> [String: Any] {
        try await ensureAccess(.reminder)
        guard let id = args["id"] as? String else { throw ToolError("id is required") }
        let r = try reminder(id: id)
        let title = r.title ?? ""
        try store.remove(r, commit: true)
        return ["deleted": true, "id": id, "title": title]
    }

    /// Finds an event; for recurring events `occurrenceStart` selects a specific occurrence.
    func event(id: String, occurrenceStart: String?) throws -> EKEvent {
        if let occurrenceStart {
            let at = try DateInput.parse(occurrenceStart, field: "occurrenceStart")
            let window = store.predicateForEvents(withStart: at.addingTimeInterval(-86400), end: at.addingTimeInterval(86400), calendars: nil)
            if let e = store.events(matching: window).first(where: {
                ($0.eventIdentifier == id || $0.calendarItemIdentifier == id) && abs($0.startDate.timeIntervalSince(at)) < 60
            }) { return e }
            throw ToolError("No occurrence of event '\(id)' starting at \(occurrenceStart)")
        }
        if let e = store.event(withIdentifier: id) ?? (store.calendarItem(withIdentifier: id) as? EKEvent) { return e }
        throw ToolError("No event with id '\(id)'")
    }

    private static func span(_ args: [String: Any]) throws -> EKSpan {
        switch args["span"] as? String ?? "this" {
        case "this": return .thisEvent
        case "future": return .futureEvents
        default: throw ToolError("span must be 'this' or 'future'")
        }
    }

    private func applyEvent(_ e: EKEvent, _ args: [String: Any]) throws {
        if let title = args["title"] as? String { e.title = title }
        if args.keys.contains("location") {
            e.structuredLocation = nil  // drop stale coordinates; geocodeLocation sets new ones
            e.location = args["location"] as? String
        }
        if args.keys.contains("notes") { e.notes = args["notes"] as? String }
        if args.keys.contains("url") { e.url = (args["url"] as? String).flatMap(URL.init(string:)) }
        if let allDay = args["allDay"] as? Bool { e.isAllDay = allDay }
        if let s = args["start"] as? String { e.startDate = try DateInput.parse(s, field: "start") }
        if let s = args["end"] as? String {
            var end = try DateInput.parse(s, field: "end")
            // All-day input "end" is inclusive (e.g. start=end=2026-12-24 is one day).
            if e.isAllDay, s.count == 10 { end = Calendar.current.date(byAdding: .day, value: 1, to: end)!.addingTimeInterval(-1) }
            e.endDate = end
        }
        if let cal = args["calendar"] as? String { e.calendar = try writableCalendar(cal, type: .event) }
        guard e.endDate >= e.startDate else { throw ToolError("end must not be before start") }
    }

    func createEvent(_ args: [String: Any]) async throws -> [String: Any] {
        try await ensureAccess(.event)
        guard let title = args["title"] as? String, !title.isEmpty else { throw ToolError("title is required") }
        guard let startText = args["start"] as? String else { throw ToolError("start is required") }
        let e = EKEvent(eventStore: store)
        e.calendar = try writableCalendar(args["calendar"] as? String, type: .event)
        e.isAllDay = args["allDay"] as? Bool ?? false
        let start = try DateInput.parse(startText, field: "start")
        e.startDate = start
        e.endDate = e.isAllDay ? start.addingTimeInterval(86399) : start.addingTimeInterval(3600)  // defaults: one day / one hour
        var rest = args
        rest["calendar"] = nil
        try applyEvent(e, rest)
        let geo = await geocodeLocation(e, args)
        try store.save(e, span: .thisEvent, commit: true)
        return Self.eventInfo(e).merging(geo) { $1 }
    }

    func updateEvent(_ args: [String: Any]) async throws -> [String: Any] {
        try await ensureAccess(.event)
        guard let id = args["id"] as? String else { throw ToolError("id is required") }
        let e = try event(id: id, occurrenceStart: args["occurrenceStart"] as? String)
        guard e.calendar?.allowsContentModifications ?? false else { throw ToolError("'\(e.calendar?.title ?? "calendar")' is read-only.") }
        try applyEvent(e, args)
        let geo = await geocodeLocation(e, args)
        try store.save(e, span: try Self.span(args), commit: true)
        return Self.eventInfo(e).merging(geo) { $1 }
    }

    func deleteEvent(_ args: [String: Any]) async throws -> [String: Any] {
        try await ensureAccess(.event)
        guard let id = args["id"] as? String else { throw ToolError("id is required") }
        let e = try event(id: id, occurrenceStart: args["occurrenceStart"] as? String)
        guard e.calendar?.allowsContentModifications ?? false else { throw ToolError("'\(e.calendar?.title ?? "calendar")' is read-only.") }
        let title = e.title ?? ""
        try store.remove(e, span: try Self.span(args), commit: true)
        return ["deleted": true, "id": id, "title": title]
    }
}
