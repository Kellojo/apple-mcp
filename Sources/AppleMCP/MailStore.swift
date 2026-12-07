import Foundation
import SQLite3

/// Mail straight from Mail's files (needs Full Disk Access): metadata and filters from Mail's own
/// SQLite database ("Envelope Index"), message text from its .emlx files, and our own index
/// (SQLite FTS5 plus derived fields like category) for full-text search.
/// Only the accounts Mail.swift hands in (the --mail-accounts allowlist) are ever read or indexed.
actor MailStore {
    struct Account {
        let id: String              // Mail's account id, also its folder name under ~/Library/Mail/V*
        let name: String
        let addresses: Set<String>  // lowercased; "from me" detection
        let special: Set<String>    // Trash and Junk mailbox paths, skipped by default
    }

    /// One message's envelope row.
    struct Row {
        let id: Int64
        let mailboxId: Int64
        let subject: String
        let sender: String
        let senderAddress: String
        let date: Date
        let read: Bool
        let flagged: Bool
        let messageId: Int64?
        let conversation: Int64?
        // From our index (nil until indexed)
        var category: String?
        var preview: String?
        var attachments: [String] = []
    }

    private let root: URL
    private let envelopePath: URL
    private var db: SQLite?
    private var lastSync = Date.distantPast
    private var columns: [String: Set<String>] = [:]
    private var unixDates = true
    private var paths: [Int64: URL] = [:]
    private static let indexVersion: Int64 = 3

    /// nil when Mail's folder can't be read (no Full Disk Access).
    init?() {
        let mail = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mail")
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: mail.path) else { return nil }
        let versions = entries.compactMap { name -> (Int, String)? in
            guard name.hasPrefix("V"), let n = Int(name.dropFirst()) else { return nil }
            return (n, name)
        }
        guard let newest = versions.max(by: { $0.0 < $1.0 }) else { return nil }
        root = mail.appendingPathComponent(newest.1)
        envelopePath = root.appendingPathComponent("MailData/Envelope Index")
        guard FileManager.default.isReadableFile(atPath: envelopePath.path) else { return nil }
    }

    nonisolated var version: String { root.lastPathComponent }

    // MARK: Database

    private func open() throws -> SQLite {
        if let db { return db }
        let dir = TokenStore.file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try SQLite(path: dir.appendingPathComponent(Self.indexFileName).path)
        let version = try db.query("PRAGMA user_version").first?[0] as? Int64 ?? 0
        if version != Self.indexVersion {
            try db.exec("DROP TABLE IF EXISTS files; DROP TABLE IF EXISTS meta; DROP TABLE IF EXISTS fts;")
        }
        try db.exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS files(rowid INTEGER PRIMARY KEY, mtime REAL NOT NULL, account TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS meta(rowid INTEGER PRIMARY KEY, category TEXT, preview TEXT, attachments TEXT,
                                            calendar INTEGER, auth TEXT, msgid TEXT, unsubscribe INTEGER);
            CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(subject, sender, body, tokenize='unicode61 remove_diacritics 2');
            PRAGMA user_version = \(Self.indexVersion);
            """)
        var envURL = URLComponents(url: envelopePath, resolvingAgainstBaseURL: false)!
        envURL.queryItems = [URLQueryItem(name: "mode", value: "ro")]
        try db.exec("ATTACH DATABASE '\(envURL.string!.replacingOccurrences(of: "'", with: "''"))' AS env")
        for table in ["messages", "recipients", "attachments", "addresses", "subjects", "mailboxes", "labels"] {
            columns[table] = Set(try db.query("SELECT name FROM env.pragma_table_info('\(table)')").compactMap { $0[0] as? String })
        }
        for needed in ["subject", "sender", "date_received", "mailbox"] where !(columns["messages"]?.contains(needed) ?? false) {
            throw ToolError("Mail's database (\(self.version)) has an unknown layout (messages.\(needed) is missing).")
        }
        let maxDate = try db.query("SELECT MAX(date_received) FROM env.messages").first?[0] as? Int64 ?? 0
        unixDates = maxDate > 1_000_000_000  // otherwise seconds since 2001 (Apple's reference date)
        self.db = db
        return db
    }

    /// One index per account allowlist, so servers with different --mail-accounts don't rebuild each other's.
    static var indexFileName: String {
        guard let allowed = Mail.allowedAccounts, !allowed.isEmpty else { return "mail-index.sqlite" }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in allowed.map({ $0.lowercased() }).sorted().joined(separator: ",").utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return "mail-index-\(String(hash, radix: 16)).sqlite"
    }

    private func has(_ table: String, _ column: String) -> Bool { columns[table]?.contains(column) ?? false }

    // MARK: Index sync

    /// Brings the index up to date with the .emlx files of the allowed accounts.
    /// Cheap when nothing changed (one directory walk); runs at most every 20 seconds unless forced.
    @discardableResult
    func sync(_ accounts: [Account], force: Bool = false) throws -> (indexed: Int, total: Int) {
        let db = try open()
        if !force, Date().timeIntervalSince(lastSync) < 20 { return (0, paths.count) }
        let allowed = Set(accounts.map(\.id))
        var onDisk: [Int64: (url: URL, mtime: Double, account: String)] = [:]
        for account in accounts {
            let dir = root.appendingPathComponent(account.id)
            guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
                                                              options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walker where url.pathExtension == "emlx" {
                guard let rowid = Int64(url.lastPathComponent.prefix { $0 != "." }) else { continue }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
                // A full .emlx beats a .partial.emlx of the same message.
                if let existing = onDisk[rowid], !existing.url.lastPathComponent.contains(".partial"), url.lastPathComponent.contains(".partial") { continue }
                onDisk[rowid] = (url, mtime, account.id)
            }
        }
        paths = onDisk.mapValues(\.url)

        var known: [Int64: Double] = [:]
        var stale: [Int64] = []
        for row in try db.query("SELECT rowid, mtime, account FROM files") {
            guard let id = row[0] as? Int64 else { continue }
            if onDisk[id] == nil || !allowed.contains(row[2] as? String ?? "") { stale.append(id); continue }
            known[id] = row[1] as? Double ?? 0
        }
        let changed = onDisk.filter { known[$0.key] != $0.value.mtime }.map(\.key).sorted()

        try db.exec("BEGIN")
        do {
            for id in stale {
                try db.run("DELETE FROM files WHERE rowid = ?", [id])
                try db.run("DELETE FROM meta WHERE rowid = ?", [id])
                try db.run("DELETE FROM fts WHERE rowid = ?", [id])
            }
            for chunk in stride(from: 0, to: changed.count, by: 400).map({ Array(changed[$0..<min($0 + 400, changed.count)]) }) {
                let headers = try envelopeHeaders(chunk, db: db)
                for id in chunk {
                    guard let file = onDisk[id], let data = try? Data(contentsOf: file.url, options: .mappedIfSafe),
                          let raw = MIME.emlxMessage(data) else { continue }
                    let parsed = MIME.parse(raw)
                    let body = parsed.text()
                    let h = headers[id] ?? (MIME.decodeWords(parsed.headers["subject"] ?? ""), MIME.decodeWords(parsed.headers["from"] ?? ""))
                    let category = MailText.category(subject: h.subject, sender: h.sender, headers: parsed.headers,
                                                     hasCalendar: parsed.hasCalendar, body: body)
                    let preview = String(body.replacingOccurrences(of: "\\(?\\s*https?://\\S+\\s*\\)?", with: " ", options: .regularExpression)
                        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces).prefix(240))
                    let names = try JSONSerialization.data(withJSONObject: parsed.attachments.map(\.name))
                    try db.run("DELETE FROM fts WHERE rowid = ?", [id])
                    try db.run("INSERT INTO fts(rowid, subject, sender, body) VALUES (?, ?, ?, ?)", [id, h.subject, h.sender, body])
                    try db.run("INSERT OR REPLACE INTO meta(rowid, category, preview, attachments, calendar, auth, msgid, unsubscribe) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                               [id, category, preview, String(decoding: names, as: UTF8.self), parsed.hasCalendar ? 1 : 0,
                                Self.authSummary(parsed.headers["authentication-results"]), parsed.headers["message-id"],
                                parsed.headers["list-unsubscribe"] != nil ? 1 : 0])
                    try db.run("INSERT OR REPLACE INTO files(rowid, mtime, account) VALUES (?, ?, ?)", [id, file.mtime, file.account])
                }
            }
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
        lastSync = Date()
        return (changed.count, onDisk.count)
    }

    private func envelopeHeaders(_ ids: [Int64], db: SQLite) throws -> [Int64: (subject: String, sender: String)] {
        guard !ids.isEmpty else { return [:] }
        let rows = try db.query("""
            SELECT m.ROWID, s.subject, a.address, a.comment FROM env.messages m
            LEFT JOIN env.subjects s ON s.ROWID = m.subject LEFT JOIN env.addresses a ON a.ROWID = m.sender
            WHERE m.ROWID IN (\(ids.map(String.init).joined(separator: ",")))
            """)
        var out: [Int64: (String, String)] = [:]
        for r in rows {
            guard let id = r[0] as? Int64 else { continue }
            out[id] = (r[1] as? String ?? "", Self.sender(address: r[2] as? String, name: r[3] as? String))
        }
        return out
    }

    /// "spf=pass dkim=pass dmarc=pass" from an Authentication-Results header.
    static func authSummary(_ header: String?) -> String? {
        guard let header = header?.lowercased() else { return nil }
        let parts = ["spf", "dkim", "dmarc"].compactMap { key -> String? in
            guard let r = header.range(of: "\(key)=") else { return nil }
            let value = header[r.upperBound...].prefix { $0.isLetter }
            return value.isEmpty ? nil : "\(key)=\(value)"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: Mailboxes and rows

    private struct Box { let account: Account; let path: String }

    /// Mailboxes of the allowed accounts, keyed by Mail's mailbox ROWID (url = scheme://ACCOUNT-ID/path).
    private func boxes(_ accounts: [Account], db: SQLite) throws -> [Int64: Box] {
        let byId = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        var out: [Int64: Box] = [:]
        for row in try db.query("SELECT ROWID, url FROM env.mailboxes") {
            guard let id = row[0] as? Int64, let url = row[1] as? String, let parsed = Self.mailbox(url),
                  let account = byId[parsed.accountId] else { continue }
            out[id] = Box(account: account, path: parsed.path)
        }
        return out
    }

    private func pick(_ all: [Int64: Box], refs: [String]?) throws -> [Int64: Box] {
        guard let refs, !refs.isEmpty else { return all.filter { !$0.value.account.special.contains($0.value.path) } }
        var picked: [Int64: Box] = [:]
        for ref in refs {
            let r = ref.lowercased()
            var hit = all.filter { $0.value.path.lowercased() == r }
            if hit.isEmpty { hit = all.filter { $0.value.path.split(separator: "/").last?.lowercased() == r } }
            guard !hit.isEmpty else { throw ToolError("No mailbox '\(ref)'. Use list_mailboxes to see the paths.") }
            picked.merge(hit) { a, _ in a }
        }
        return picked
    }

    /// Gmail keeps each message once (in All Mail) and records Inbox and other labels in `labels`.
    private var hasLabels: Bool { has("labels", "message_id") && has("labels", "mailbox_id") }

    private func inBoxes(_ ids: some Collection<Int64>) -> String {
        let list = ids.map(String.init).joined(separator: ",")
        guard hasLabels else { return "m.mailbox IN (\(list))" }
        return "(m.mailbox IN (\(list)) OR m.ROWID IN (SELECT l.message_id FROM env.labels l WHERE l.mailbox_id IN (\(list))))"
    }

    /// Trash and Junk by mailbox or (Gmail) label.
    private func notSpecial(_ all: [Int64: Box]) -> String {
        let special = all.filter { $0.value.account.special.contains($0.value.path) }.keys
        guard !special.isEmpty else { return "" }
        let list = special.map(String.init).joined(separator: ",")
        var sql = " AND m.mailbox NOT IN (\(list))"
        if hasLabels { sql += " AND m.ROWID NOT IN (SELECT l.message_id FROM env.labels l WHERE l.mailbox_id IN (\(list)))" }
        return sql
    }

    /// Label mailboxes per message (Gmail), for showing "INBOX" instead of "All Mail".
    private func labels(_ ids: [Int64], db: SQLite) throws -> [Int64: [Int64]] {
        guard hasLabels, !ids.isEmpty else { return [:] }
        var out: [Int64: [Int64]] = [:]
        for r in try db.query("SELECT message_id, mailbox_id FROM env.labels WHERE message_id IN (\(ids.map(String.init).joined(separator: ",")))") {
            if let m = r[0] as? Int64, let b = r[1] as? Int64 { out[m, default: []].append(b) }
        }
        return out
    }

    private var rowSelect: String {
        """
        SELECT m.ROWID, m.mailbox, s.subject, a.address, a.comment, m.date_received,
               \(has("messages", "read") ? "m.read" : "0"), \(has("messages", "flagged") ? "m.flagged" : "0"),
               \(has("messages", "message_id") ? "m.message_id" : "NULL"),
               \(has("messages", "conversation_id") ? "m.conversation_id" : "NULL"),
               mt.category, mt.preview, mt.attachments,
               \(has("messages", "automated_conversation") ? "m.automated_conversation" : "0"),
               \(has("messages", "list_id_hash") ? "m.list_id_hash" : "0"), \(has("messages", "unsubscribe_type") ? "m.unsubscribe_type" : "0")
        FROM env.messages m
        LEFT JOIN env.subjects s ON s.ROWID = m.subject LEFT JOIN env.addresses a ON a.ROWID = m.sender
        LEFT JOIN main.meta mt ON mt.rowid = m.ROWID
        """
    }

    private func row(_ r: [Any?]) -> Row? {
        guard let id = r[0] as? Int64, let box = r[1] as? Int64 else { return nil }
        var row = Row(id: id, mailboxId: box, subject: r[2] as? String ?? "",
                      sender: Self.sender(address: r[3] as? String, name: r[4] as? String),
                      senderAddress: (r[3] as? String ?? "").lowercased(), date: appleDate(r[5] as? Int64 ?? 0),
                      read: (r[6] as? Int64 ?? 0) != 0, flagged: (r[7] as? Int64 ?? 0) != 0,
                      messageId: (r[8] as? Int64).flatMap { $0 == 0 ? nil : $0 }, conversation: r[9] as? Int64)
        row.category = r[10] as? String
        // Mail's own signals catch mailing lists and automated senders the rules miss.
        if row.category == "personal" || row.category == nil {
            if (r[14] as? Int64 ?? 0) != 0 || (r[15] as? Int64 ?? 0) != 0 { row.category = "newsletter" }
            else if (r[13] as? Int64 ?? 0) != 0 { row.category = "notification" }
        }
        row.preview = r[11] as? String
        if let json = (r[12] as? String)?.data(using: .utf8) { row.attachments = (try? JSONSerialization.jsonObject(with: json)) as? [String] ?? [] }
        return row
    }

    /// Duplicates (Gmail keeps each message in INBOX and All Mail): keep the inbox copy, else the first.
    private func dedupe(_ rows: [Row], boxes: [Int64: Box]) -> [Row] {
        var best: [Int64: (id: Int64, inbox: Bool)] = [:]
        for r in rows {
            guard let mid = r.messageId else { continue }
            let inbox = boxes[r.mailboxId]?.path.lowercased() == "inbox"
            if let current = best[mid], current.inbox || !inbox { continue }
            best[mid] = (r.id, inbox)
        }
        return rows.filter { r in r.messageId.map { best[$0]?.id == r.id } ?? true }
    }

    // MARK: Search

    struct Filter {
        var query: String?
        var from: String?
        var to: String?
        var participants: String?
        var subject: String?
        var after: Date?
        var before: Date?
        var unread: Bool?
        var flagged: Bool?
        var hasAttachment: Bool?
        var categories: [String]?
        var needsReply: Bool?
        var mailboxes: [String]?
        var fromMe: Bool?
        var minRowId: Int64?
        var offset = 0
        var limit = 25
        var detailed = false
        var ascending = false
        var byRowId = false
    }

    struct Page {
        var items: [[String: Any]]
        var total: Int
        var searched: [String]
        var indexed: Int
        var maxRowId: Int64
    }

    func search(_ f: Filter, accounts: [Account], revealCodes: Bool) throws -> Page {
        let index = try sync(accounts)
        let db = try open()
        let all = try boxes(accounts, db: db)
        let boxes = try pick(all, refs: f.mailboxes)
        guard !boxes.isEmpty else { return Page(items: [], total: 0, searched: [], indexed: index.total, maxRowId: 0) }

        var sql = rowSelect + " WHERE " + inBoxes(boxes.keys)
        if f.mailboxes?.isEmpty ?? true { sql += notSpecial(all) }
        var args: [Any?] = []
        if has("messages", "deleted") { sql += " AND m.deleted = 0" }
        if let after = f.after { sql += " AND m.date_received >= ?"; args.append(dbDate(after)) }
        if let before = f.before { sql += " AND m.date_received < ?"; args.append(dbDate(before)) }
        if let minRowId = f.minRowId { sql += " AND m.ROWID > ?"; args.append(minRowId) }
        if let unread = f.unread, has("messages", "read") { sql += " AND m.read = ?"; args.append(unread ? 0 : 1) }
        if let flagged = f.flagged, has("messages", "flagged") { sql += " AND m.flagged = ?"; args.append(flagged ? 1 : 0) }
        for (value, isParticipants) in [(f.to, false), (f.participants, true)] {
            guard let value, has("recipients", "message"), has("recipients", "address") else { continue }
            let typeFilter = has("recipients", "type") ? " AND r.type IN (0,1,2)" : ""
            let like = "%" + value.replacingOccurrences(of: "%", with: "") + "%"
            if isParticipants {
                sql += " AND (a.address LIKE ? OR a.comment LIKE ? OR m.ROWID IN (SELECT r.message FROM env.recipients r JOIN env.addresses ra ON ra.ROWID = r.address WHERE (ra.address LIKE ? OR ra.comment LIKE ?)\(typeFilter)))"
                args += [like, like, like, like]
            } else {
                sql += " AND m.ROWID IN (SELECT r.message FROM env.recipients r JOIN env.addresses ra ON ra.ROWID = r.address WHERE (ra.address LIKE ? OR ra.comment LIKE ?)\(typeFilter))"
                args += [like, like]
            }
        }
        if let hasAttachment = f.hasAttachment {
            let attachmentTable = has("attachments", "message")
            let exists = attachmentTable ? "EXISTS (SELECT 1 FROM env.attachments x WHERE x.message = m.ROWID)" : "(mt.attachments IS NOT NULL AND mt.attachments != '[]')"
            sql += hasAttachment ? " AND \(exists)" : " AND NOT \(exists)"
        }
        sql += " ORDER BY \(f.byRowId ? "m.ROWID" : "m.date_received") \(f.ascending ? "ASC" : "DESC")"
        var rows = try db.query(sql, args).compactMap(row)

        // Text: the FTS index covers subject, sender and body (word prefixes, accents ignored);
        // messages without a downloaded body still match on subject and sender.
        var snippets: [Int64: String] = [:]
        let words = f.query.map(Self.words) ?? []
        if !words.isEmpty {
            let match = words.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }.joined(separator: " ")
            for r in try db.query("SELECT rowid, snippet(fts, 2, '[', ']', '…', 16) FROM fts WHERE fts MATCH ?", [match]) {
                if let id = r[0] as? Int64 { snippets[id] = r[1] as? String ?? "" }
            }
            rows = rows.filter { r in
                if snippets[r.id] != nil { return true }
                let hay = Self.fold(r.subject + " " + r.sender)
                return words.allSatisfy { hay.contains(Self.fold($0)) }
            }
        }
        if let from = f.from.map(Self.fold) { rows = rows.filter { Self.fold($0.sender).contains(from) } }
        if let subject = f.subject.map(Self.fold) { rows = rows.filter { Self.fold($0.subject).contains(subject) } }
        if let fromMe = f.fromMe {
            let mine = Set(accounts.flatMap(\.addresses))
            rows = rows.filter { mine.contains($0.senderAddress) == fromMe }
        }
        if let cats = f.categories, !cats.isEmpty { rows = rows.filter { cats.contains($0.category ?? "personal") } }
        rows = dedupe(rows, boxes: boxes)

        var status: [Int64: String] = [:]
        if f.needsReply != nil {
            status = try awaiting(rows, accounts: accounts, boxes: all, db: db)
            // One hit per conversation: its latest message, the one that's waiting.
            let last = try latest(rows, boxes: all, db: db)
            rows = rows.filter { r in
                let isLatest = r.conversation.map { last[$0]?.id == r.id } ?? true
                return (status[r.id] == "me" && isLatest) == f.needsReply!
            }
        }
        let page = Array(rows.dropFirst(f.offset).prefix(f.limit))
        if f.needsReply == nil { status = try awaiting(page, accounts: accounts, boxes: all, db: db) }
        let recipients = f.detailed ? try self.recipients(page.map(\.id), db: db) : [:]
        let labels = try self.labels(page.map(\.id), db: db)

        let items: [[String: Any]] = page.map { r in
            let box = display(r, labels: labels[r.id] ?? [], all: all)
            let security = r.category == "security" && !revealCodes
            var item: [String: Any] = [
                "ref": "m\(r.id)", "account": box.account.name, "mailbox": box.path, "id": r.id,
                "subject": r.subject, "from": r.sender, "date": AppleData.iso(r.date),
                "read": r.read, "flagged": r.flagged, "category": r.category ?? NSNull(),
            ]
            if let conv = r.conversation { item["threadRef"] = "t\(conv)" }
            if let status = status[r.id] { item["awaitingReplyFrom"] = status }
            if !r.attachments.isEmpty { item["attachments"] = r.attachments }
            var snippet = snippets[r.id].map { $0.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression) } ?? r.preview
            if security { snippet = snippet.map(MailText.redactCodes) }
            if let snippet, !snippet.isEmpty { item[snippets[r.id] != nil ? "match" : "snippet"] = snippet }
            if f.detailed {
                item["to"] = recipients[r.id]?.to ?? []
                item["cc"] = recipients[r.id]?.cc ?? []
            }
            return item
        }
        let searched = Set(boxes.values.map { "\($0.account.name): \($0.path)" }).sorted()
        let maxRowId = (try db.query("SELECT MAX(ROWID) FROM env.messages").first?[0] as? Int64) ?? 0
        return Page(items: items, total: rows.count, searched: searched, indexed: index.total, maxRowId: maxRowId)
    }

    /// The mailbox to show: a label mailbox like INBOX beats Gmail's All Mail.
    private func display(_ r: Row, labels: [Int64], all: [Int64: Box]) -> Box {
        let candidates = labels.compactMap { all[$0] }
        if let inbox = candidates.first(where: { $0.path.lowercased() == "inbox" }) { return inbox }
        return all[r.mailboxId] ?? candidates.first ?? Box(account: all.values.first!.account, path: "?")
    }

    /// Who owes the next message in each row's conversation: "me", "them" or "none".
    private static let noReplyCategories: Set<String> = ["newsletter", "notification", "security", "shipping", "receipt", "invite"]

    /// The latest message of each row's conversation.
    private func latest(_ rows: [Row], boxes: [Int64: Box], db: SQLite) throws -> [Int64: Row] {
        let convs = Set(rows.compactMap(\.conversation))
        var last: [Int64: Row] = [:]
        let usable = boxes.filter { !$0.value.account.special.contains($0.value.path) }.keys
        guard !convs.isEmpty, !usable.isEmpty else { return last }
        for chunk in stride(from: 0, to: convs.count, by: 500).map({ Array(Array(convs)[$0..<min($0 + 500, convs.count)]) }) {
            let sql = rowSelect + " WHERE m.conversation_id IN (\(chunk.map(String.init).joined(separator: ","))) AND " + inBoxes(usable)
                + notSpecial(boxes) + (has("messages", "deleted") ? " AND m.deleted = 0" : "")
            for r in try db.query(sql).compactMap(row) {
                guard let c = r.conversation else { continue }
                if let cur = last[c], cur.date >= r.date { continue }
                last[c] = r
            }
        }
        return last
    }

    private func awaiting(_ rows: [Row], accounts: [Account], boxes: [Int64: Box], db: SQLite) throws -> [Int64: String] {
        let mine = Set(accounts.flatMap(\.addresses))
        let convs = Set(rows.compactMap(\.conversation))
        var last: [Int64: Row] = [:]
        let usable = boxes.filter { !$0.value.account.special.contains($0.value.path) }.keys
        if !convs.isEmpty, !usable.isEmpty {
            for chunk in stride(from: 0, to: convs.count, by: 500).map({ Array(Array(convs)[$0..<min($0 + 500, convs.count)]) }) {
                let sql = rowSelect + " WHERE m.conversation_id IN (\(chunk.map(String.init).joined(separator: ","))) AND " + inBoxes(usable)
                    + notSpecial(boxes) + (has("messages", "deleted") ? " AND m.deleted = 0" : "")
                for r in try db.query(sql).compactMap(row) {
                    guard let c = r.conversation else { continue }
                    if let cur = last[c], cur.date >= r.date { continue }
                    last[c] = r
                }
            }
        }
        var out: [Int64: String] = [:]
        for r in rows {
            let l = r.conversation.flatMap { last[$0] } ?? r
            if mine.contains(l.senderAddress) { out[r.id] = "them"; continue }
            let automated = Self.noReplyCategories.contains(l.category ?? "") || MailText.isAutomated(l.sender)
            out[r.id] = automated ? "none" : "me"
        }
        return out
    }

    private func recipients(_ ids: [Int64], db: SQLite) throws -> [Int64: (to: [String], cc: [String])] {
        guard !ids.isEmpty, has("recipients", "message"), has("recipients", "address") else { return [:] }
        let type = has("recipients", "type") ? "r.type" : "0"
        let order = has("recipients", "position") ? " ORDER BY r.position" : ""
        var out: [Int64: (to: [String], cc: [String])] = [:]
        for r in try db.query("SELECT r.message, \(type), a.address, a.comment FROM env.recipients r JOIN env.addresses a ON a.ROWID = r.address WHERE r.message IN (\(ids.map(String.init).joined(separator: ",")))\(order)") {
            guard let id = r[0] as? Int64 else { continue }
            let who = Self.sender(address: r[2] as? String, name: r[3] as? String)
            var entry = out[id] ?? ([], [])
            if (r[1] as? Int64 ?? 0) == 1 { entry.cc.append(who) } else if (r[1] as? Int64 ?? 0) == 0 { entry.to.append(who) }
            out[id] = entry
        }
        return out
    }

    // MARK: Messages

    /// `mailbox` is where Mail stores it (what Mail.app scripting needs); `shownMailbox` prefers a label like INBOX.
    struct Located { let account: Account; let mailbox: String; let shownMailbox: String; let row: Row }

    /// Finds a message by its ROWID, but only in the allowed accounts.
    func locate(_ id: Int64, accounts: [Account]) throws -> Located {
        let db = try open()
        let all = try boxes(accounts, db: db)
        guard let r = try db.query(rowSelect + " WHERE m.ROWID = ?", [id]).compactMap(row).first, let box = all[r.mailboxId] else {
            throw ToolError("No message m\(id) in the allowed accounts (it may have been moved or deleted; search again).")
        }
        let shown = display(r, labels: try labels([id], db: db)[id] ?? [], all: all)
        return Located(account: box.account, mailbox: box.path, shownMailbox: shown.path, row: r)
    }

    /// The raw RFC 822 message from Mail's .emlx file, or nil when Mail hasn't downloaded it.
    func raw(_ id: Int64, accounts: [Account]) throws -> Data? {
        try sync(accounts)
        if paths[id] == nil { try sync(accounts, force: true) }
        guard let url = paths[id], let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return MIME.emlxMessage(data).map { Data($0) }
    }

    func meta(_ id: Int64) throws -> (category: String?, auth: String?) {
        let r = try open().query("SELECT category, auth FROM meta WHERE rowid = ?", [id]).first
        return (r?[0] as? String, r?[1] as? String)
    }

    func recipientsOf(_ id: Int64) throws -> (to: [String], cc: [String]) {
        try recipients([id], db: try open())[id] ?? ([], [])
    }

    /// The messages of a conversation in the allowed accounts (Trash and Junk left out), newest first, deduplicated.
    func thread(_ ref: String, accounts: [Account]) throws -> (rows: [Row], boxes: [Int64: String], status: [String: Any]) {
        try sync(accounts)
        let db = try open()
        let all = try boxes(accounts, db: db)
        let usable = all.filter { !$0.value.account.special.contains($0.value.path) }
        var rows: [Row]
        let inUsable = " AND " + inBoxes(usable.keys) + notSpecial(all) + (has("messages", "deleted") ? " AND m.deleted = 0" : "")
        var conversation: Int64?
        if ref.hasPrefix("t"), let c = Int64(ref.dropFirst()) {
            conversation = c
        } else if ref.hasPrefix("m"), let id = Int64(ref.dropFirst()) {
            let located = try locate(id, accounts: accounts)
            conversation = located.row.conversation
            if conversation == nil {
                // No conversation ids in this Mail version: group by subject without Re:/Fwd: prefixes.
                let base = Self.baseSubject(located.row.subject)
                rows = try db.query(rowSelect + " WHERE 1" + inUsable).compactMap(row).filter { Self.baseSubject($0.subject) == base }
                return finish(rows, all: all, accounts: accounts)
            }
        } else {
            throw ToolError("ref must be a message ref (m…) or a thread ref (t…) from search_mail")
        }
        guard let conversation, has("messages", "conversation_id") else { throw ToolError("Threads aren't available in this Mail version") }
        rows = try db.query(rowSelect + " WHERE m.conversation_id = ?" + inUsable, [conversation]).compactMap(row)
        guard !rows.isEmpty else { throw ToolError("No thread \(ref) in the allowed accounts.") }
        return finish(rows, all: all, accounts: accounts)
    }

    private func finish(_ rows: [Row], all: [Int64: Box], accounts: [Account]) -> (rows: [Row], boxes: [Int64: String], status: [String: Any]) {
        let unique = dedupe(rows.sorted { $0.date > $1.date }, boxes: all)
        let mine = Set(accounts.flatMap(\.addresses))
        var status: [String: Any] = [:]
        if let last = unique.first {
            let fromMe = mine.contains(last.senderAddress)
            let automated = Self.noReplyCategories.contains(last.category ?? "") || MailText.isAutomated(last.sender)
            status = [
                "lastFrom": last.sender,
                "lastActivity": AppleData.iso(last.date),
                "userReplied": unique.contains { mine.contains($0.senderAddress) },
                "awaitingReplyFrom": fromMe ? "them" : (automated ? "none" : "me"),
            ]
        }
        var participants: [String] = []
        for r in unique.reversed() where !participants.contains(r.sender) { participants.append(r.sender) }
        status["participants"] = participants
        return (unique, all.mapValues { "\($0.account.name): \($0.path)" }, status)
    }

    /// Mail keeps downloaded attachments next to the message: …/Attachments/<ROWID>/<part>/<name>.
    func attachmentFile(_ id: Int64, name: String) -> URL? {
        guard let emlx = paths[id] else { return nil }
        var dir = emlx.deletingLastPathComponent()
        if dir.lastPathComponent == "Messages" { dir = dir.deletingLastPathComponent() }
        let attachments = dir.appendingPathComponent("Attachments/\(id)")
        guard let walker = FileManager.default.enumerator(at: attachments, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in walker where url.lastPathComponent == name { return url }
        return nil
    }

    /// Which of these addresses you've written to, or received mail from, in the allowed accounts.
    func knownAddresses(_ addresses: [String], accounts: [Account]) throws -> Set<String> {
        let wanted = Array(Set(addresses.map { $0.lowercased() })).filter { !$0.contains("'") }
        guard !wanted.isEmpty, has("recipients", "message"), has("recipients", "address") else { return [] }
        let db = try open()
        let all = try boxes(accounts, db: db)
        let mine = accounts.flatMap(\.addresses).filter { !$0.contains("'") }
        let list = { (xs: [String]) in xs.map { "'\($0)'" }.joined(separator: ",") }
        let sql = """
            SELECT DISTINCT lower(a.address) FROM env.addresses a WHERE lower(a.address) IN (\(list(wanted))) AND (
              a.ROWID IN (SELECT r.address FROM env.recipients r JOIN env.messages m ON m.ROWID = r.message
                          JOIN env.addresses s ON s.ROWID = m.sender WHERE lower(s.address) IN (\(list(mine.isEmpty ? ["-"] : mine))))
              OR a.ROWID IN (SELECT m.sender FROM env.messages m WHERE \(inBoxes(all.keys))))
            """
        return Set(try db.query(sql).compactMap { $0[0] as? String })
    }

    /// Table and column names of Mail's database (no message data), for --debug-mail.
    func schema() throws -> [String: [String]] {
        let db = try open()
        var out: [String: [String]] = [:]
        for r in try db.query("SELECT name FROM env.sqlite_master WHERE type = 'table'") {
            guard let t = r[0] as? String, !t.contains("'") else { continue }
            out[t] = try db.query("SELECT name FROM env.pragma_table_info('\(t)')").compactMap { $0[0] as? String }
        }
        return out
    }

    // MARK: Helpers

    private func dbDate(_ d: Date) -> Int64 { Int64(unixDates ? d.timeIntervalSince1970 : d.timeIntervalSinceReferenceDate) }
    private func appleDate(_ v: Int64) -> Date {
        unixDates ? Date(timeIntervalSince1970: TimeInterval(v)) : Date(timeIntervalSinceReferenceDate: TimeInterval(v))
    }

    static func sender(address: String?, name: String?) -> String {
        let a = address ?? ""
        guard let n = name, !n.isEmpty, n != a else { return a }
        return "\(n) <\(a)>"
    }

    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    static func words(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    static func baseSubject(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        while let r = t.range(of: "^(re|aw|fw|fwd|wg|antw|sv|vs|tr)(\\[\\d+\\])?\\s*:\\s*", options: [.regularExpression, .caseInsensitive]) {
            t.removeSubrange(r)
        }
        return t.lowercased()
    }

    /// "imap://ACCOUNT-ID/%5BGmail%5D/Sent%20Mail" → ("ACCOUNT-ID", "[Gmail]/Sent Mail")
    static func mailbox(_ url: String) -> (accountId: String, path: String)? {
        guard let schemeEnd = url.range(of: "://") else { return nil }
        let rest = url[schemeEnd.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let account = String(rest[..<slash])
        let path = String(rest[rest.index(after: slash)...])
        return (account, path.removingPercentEncoding ?? path)
    }
}

// MARK: - SQLite

/// A minimal synchronous SQLite wrapper (used from inside the MailStore actor only).
final class SQLite {
    private var handle: OpaquePointer?

    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
            defer { sqlite3_close(handle) }
            throw ToolError("Could not open \(path): \(String(cString: sqlite3_errmsg(handle)))")
        }
        sqlite3_busy_timeout(handle, 5000)
    }

    deinit { sqlite3_close(handle) }

    private var message: String { String(cString: sqlite3_errmsg(handle)) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw ToolError("SQLite: \(message)") }
    }

    func run(_ sql: String, _ args: [Any?] = []) throws { _ = try query(sql, args) }

    func query(_ sql: String, _ args: [Any?] = []) throws -> [[Any?]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw ToolError("SQLite: \(message)") }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, arg) in args.enumerated() {
            let idx = Int32(i + 1)
            switch arg {
            case nil: sqlite3_bind_null(stmt, idx)
            case let v as Int64: sqlite3_bind_int64(stmt, idx, v)
            case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Double: sqlite3_bind_double(stmt, idx, v)
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, transient)
            default: sqlite3_bind_text(stmt, idx, "\(arg!)", -1, transient)
            }
        }
        var rows: [[Any?]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw ToolError("SQLite: \(message)") }
            var row: [Any?] = []
            for c in 0..<sqlite3_column_count(stmt) {
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER: row.append(sqlite3_column_int64(stmt, c))
                case SQLITE_FLOAT: row.append(sqlite3_column_double(stmt, c))
                case SQLITE_TEXT: row.append(String(cString: sqlite3_column_text(stmt, c)))
                case SQLITE_NULL: row.append(nil)
                default: row.append(nil)
                }
            }
            rows.append(row)
        }
        return rows
    }
}
