import Foundation

/// Read-only access to Apple Mail by scripting Mail.app (JavaScript for Automation via osascript).
/// Mail has no public framework, so this needs the Automation permission for Mail; it needs no Full
/// Disk Access and no passwords. Only mail that Mail.app on this Mac has downloaded is visible.
final class Mail {
    /// One osascript run per call; a hung Mail.app can't block the server forever.
    private let timeout: TimeInterval = 60

    func mailboxes(account: String?) async throws -> [[String: Any]] {
        let out = try await run("mailboxes", ["account": account ?? NSNull()])
        return out as? [[String: Any]] ?? []
    }

    struct Query {
        var account: String?
        var mailboxes: [String]?
        var query: String?
        var from: String?
        var subject: String?
        var after: Date?
        var before: Date?
        var unread: Bool?
        var flagged: Bool?
        var offset: Int
        var limit: Int
    }

    func search(_ q: Query) async throws -> (items: [[String: Any]], total: Int, searched: [String]) {
        let args: [String: Any] = [
            "account": q.account ?? NSNull(),
            "mailboxes": q.mailboxes ?? NSNull(),
            "query": q.query ?? NSNull(),
            "from": q.from ?? NSNull(),
            "subject": q.subject ?? NSNull(),
            "after": q.after.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull(),
            "before": q.before.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull(),
            "unread": q.unread ?? NSNull(),
            "flagged": q.flagged ?? NSNull(),
            "offset": q.offset,
            "limit": q.limit,
        ]
        guard let out = try await run("search", args) as? [String: Any] else { throw ToolError("Unexpected reply from Mail") }
        let items = (out["items"] as? [[String: Any]] ?? []).map(Self.withLocalDates)
        return (items, out["total"] as? Int ?? items.count, out["searched"] as? [String] ?? [])
    }

    func message(account: String, mailbox: String, id: Int, maxChars: Int) async throws -> [String: Any] {
        guard var m = try await run("get", ["account": account, "mailbox": mailbox, "id": id]) as? [String: Any] else {
            throw ToolError("Unexpected reply from Mail")
        }
        m = Self.withLocalDates(m)
        if let content = m["content"] as? String {
            // Mail's plain-text rendering is full of blank lines from HTML layouts.
            // U+FFFC marks where inline images were.
            let text = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{FFFC}", with: "")
                .replacingOccurrences(of: "\n[ \t\u{00A0}]*(\n[ \t\u{00A0}]*){2,}", with: "\n\n", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            m["contentLength"] = text.count
            if text.count > maxChars {
                m["content"] = String(text.prefix(maxChars))
                m["contentTruncated"] = true
            } else {
                m["content"] = text
                m["contentTruncated"] = false
            }
        } else {
            m["content"] = NSNull()
            m["hint"] = "Mail hasn't downloaded this message's body. Open it in Mail.app once, then try again."
        }
        return m
    }

    // MARK: osascript

    private static func withLocalDates(_ item: [String: Any]) -> [String: Any] {
        var item = item
        for key in ["date", "dateSent"] {
            if let ms = item[key] as? Double { item[key] = AppleData.iso(Date(timeIntervalSince1970: ms / 1000)) }
        }
        return item
    }

    private func run(_ op: String, _ args: [String: Any]) async throws -> Any {
        let request = try JSONSerialization.data(withJSONObject: ["op": op, "args": args])
        let timeout = self.timeout
        typealias Result = (stdout: Data, stderr: Data, status: Int32, timedOut: Bool)
        let (stdout, stderr, status, timedOut) = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-l", "JavaScript", "-e", Self.script, String(decoding: request, as: UTF8.self)]
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                do { try p.run() } catch { cont.resume(throwing: error); return }
                var timedOut = false
                let killer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                // Drain stderr concurrently so a chatty error can't fill its pipe and stall stdout.
                var errData = Data()
                let errDone = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); errDone.signal() }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                errDone.wait()
                p.waitUntilExit()
                killer.cancel()
                cont.resume(returning: (outData, errData, p.terminationStatus, timedOut))
            }
        }
        if timedOut {
            throw ToolError("Mail didn't answer within \(Int(timeout)) s. Narrow the search (a mailbox, 'after'/'before') or check that Mail.app isn't stuck.")
        }
        let errText = String(decoding: stderr, as: UTF8.self)
        if status != 0 {
            throw Self.friendly(errText.isEmpty ? "osascript exited with status \(status)" : errText)
        }
        guard let reply = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] else {
            throw ToolError("Unexpected reply from Mail: \(String(decoding: stdout.prefix(300), as: UTF8.self))")
        }
        if let message = reply["error"] as? String { throw Self.friendly(message) }
        return reply["ok"] ?? NSNull()
    }

    private static func friendly(_ message: String) -> ToolError {
        let m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.contains("-1743") || m.localizedCaseInsensitiveContains("not authorized") || m.localizedCaseInsensitiveContains("nicht berechtigt") {
            return ToolError("apple-mcp isn't allowed to control Mail. Allow it in System Settings → Privacy & Security → Automation → apple-mcp → Mail, then try again.")
        }
        if m.contains("-600") || m.contains("-609") {
            return ToolError("Couldn't reach Mail.app. Open Mail and try again.")
        }
        return ToolError(m)
    }

    // MARK: JXA

    /// Bulk property reads (`spec.subject()` on a whole message list) are one Apple event each, so a
    /// mailbox costs a handful of events instead of one per message. Date/read/flag filters run
    /// inside Mail via `whose`; text filters run here.
    private static let script = #"""
    function run(argv) {
      const req = JSON.parse(argv[0]);
      const M = Application("Mail");
      try {
        return JSON.stringify({ ok: OPS[req.op](M, req.args || {}) });
      } catch (e) {
        return JSON.stringify({ error: String((e && e.message) || e) });
      }
    }

    function fail(msg) { throw new Error(msg); }
    function lower(s) { return (s || "").toLowerCase(); }

    // Mail's container chain ends at the account, which isn't part of the mailbox path.
    function pathOf(mb, accountName) {
      const parts = [mb.name()];
      let c = mb;
      for (let i = 0; i < 12; i++) {
        try { c = c.container(); const n = c.name(); if (!n) break; parts.unshift(n); } catch (e) { break; }
      }
      if (parts.length > 1 && parts[0] === accountName) parts.shift();
      return parts.join("/");
    }

    function accounts(M, name) {
      const all = M.accounts().filter(a => { try { return a.enabled(); } catch (e) { return true; } });
      if (name == null) return all;
      const hit = all.filter(a => lower(a.name()) === lower(name));
      if (!hit.length) fail("No Mail account named '" + name + "'. Accounts: " + all.map(a => a.name()).join(", "));
      return hit;
    }

    function boxesOf(acct) {
      const name = acct.name();
      return acct.mailboxes().map(mb => ({ mb: mb, path: pathOf(mb, name), account: name }));
    }

    function findBox(boxes, ref) {
      const r = lower(ref);
      let hit = boxes.filter(b => lower(b.path) === r);
      if (!hit.length) hit = boxes.filter(b => lower(b.path.split("/").pop()) === r);
      return hit;
    }

    // Trash and junk of every account, by "account/path".
    function specialKeys(M) {
      const keys = {};
      for (const top of [M.trashMailbox, M.junkMailbox]) {
        try { for (const mb of top.mailboxes()) { const n = mb.account().name(); keys[n + "\u0001" + pathOf(mb, n)] = true; } } catch (e) {}
      }
      return keys;
    }

    const OPS = {
      mailboxes(M, a) {
        return accounts(M, a.account).map(acct => {
          let emails = [];
          try { emails = acct.emailAddresses(); } catch (e) {}
          return {
            account: acct.name(),
            emailAddresses: emails,
            mailboxes: boxesOf(acct).map(b => {
              const out = { path: b.path };
              try { out.unread = b.mb.unreadCount(); } catch (e) {}
              try { out.messages = b.mb.messages.length; } catch (e) {}
              return out;
            }),
          };
        });
      },

      search(M, a) {
        const accts = accounts(M, a.account);
        const all = [].concat(...accts.map(boxesOf));
        let boxes;
        if (a.mailboxes && a.mailboxes.length) {
          boxes = [];
          for (const ref of a.mailboxes) {
            const hit = findBox(all, ref);
            if (!hit.length) fail("No mailbox '" + ref + "'. Use list_mailboxes to see the paths.");
            boxes.push(...hit);
          }
        } else {
          const special = specialKeys(M);
          boxes = all.filter(b => !special[b.account + "\u0001" + b.path]);
        }
        // Inbox first, so a message that is also in an "All Mail" view is reported from the inbox.
        boxes.sort((x, y) => (lower(y.path) === "inbox") - (lower(x.path) === "inbox"));

        const conds = [];
        if (a.after != null) conds.push({ dateReceived: { _greaterThanEquals: new Date(a.after) } });
        if (a.before != null) conds.push({ dateReceived: { _lessThan: new Date(a.before) } });
        if (a.unread != null) conds.push({ readStatus: !a.unread });
        if (a.flagged != null) conds.push({ flaggedStatus: a.flagged });
        const query = lower(a.query), from = lower(a.from), subject = lower(a.subject);

        const seen = {};
        const items = [];
        for (const b of boxes) {
          const spec = conds.length === 0 ? b.mb.messages
            : b.mb.messages.whose(conds.length === 1 ? conds[0] : { _and: conds });
          const ids = spec.id();
          if (!ids.length) continue;
          const subj = spec.subject(), snd = spec.sender(), dates = spec.dateReceived(),
                read = spec.readStatus(), flag = spec.flaggedStatus(), mids = spec.messageId();
          const n = Math.min(ids.length, subj.length, snd.length, dates.length, read.length, flag.length, mids.length);
          for (let i = 0; i < n; i++) {
            const s = subj[i] || "", f = snd[i] || "";
            if (from && !lower(f).includes(from)) continue;
            if (subject && !lower(s).includes(subject)) continue;
            if (query && !lower(s).includes(query) && !lower(f).includes(query)) continue;
            const mid = mids[i];
            if (mid) { if (seen[mid]) continue; seen[mid] = true; }
            items.push({
              id: ids[i], account: b.account, mailbox: b.path,
              subject: s, from: f, date: dates[i] ? dates[i].getTime() : null,
              read: read[i], flagged: flag[i],
            });
          }
        }
        items.sort((x, y) => (y.date || 0) - (x.date || 0));
        return {
          total: items.length,
          items: items.slice(a.offset || 0, (a.offset || 0) + (a.limit || 50)),
          searched: boxes.map(b => b.account + ": " + b.path),
        };
      },

      get(M, a) {
        const acct = accounts(M, a.account)[0];
        const hit = findBox(boxesOf(acct), a.mailbox);
        if (!hit.length) fail("No mailbox '" + a.mailbox + "' in '" + a.account + "'.");
        const b = hit[0];
        const m = b.mb.messages.byId(a.id);
        if (!m.exists()) fail("No message " + a.id + " in " + a.account + ": " + b.path + " (it may have been moved or deleted; search again).");
        const people = list => {
          try {
            const names = list.name(), addrs = list.address();
            return addrs.map((addr, i) => names[i] ? names[i] + " <" + addr + ">" : addr);
          } catch (e) { return []; }
        };
        const out = {
          id: a.id, account: b.account, mailbox: b.path,
          messageId: m.messageId(), subject: m.subject(), from: m.sender(),
          to: people(m.toRecipients), cc: people(m.ccRecipients),
          date: m.dateReceived() ? m.dateReceived().getTime() : null,
          dateSent: m.dateSent() ? m.dateSent().getTime() : null,
          read: m.readStatus(), flagged: m.flaggedStatus(),
        };
        try { const r = m.replyTo(); if (r && r !== out.from) out.replyTo = r; } catch (e) {}
        try {
          const atts = m.mailAttachments;
          const names = atts.name(), sizes = atts.fileSize(), types = atts.mimeType();
          out.attachments = names.map((n, i) => ({ name: n, bytes: sizes[i], mimeType: types[i] }));
        } catch (e) { out.attachments = []; }
        out.content = m.content();
        return out;
      },
    };
    """#
}
