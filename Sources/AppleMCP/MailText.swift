import Foundation

/// Derived fields and text clean-up for mail: categories, quoted-history stripping,
/// fact extraction and one-time-code redaction. Rules only, no model: they run on every message.
enum MailText {
    // MARK: Categories

    static let categories = ["security", "invite", "shipping", "receipt", "newsletter", "notification", "personal"]

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static let securityWords = regex(
        "security alert|sicherheitswarnung|sicherheitshinweis|verification code|verify your|bestätigungscode|best[aä]tigen sie|"
        + "password reset|reset your password|passwort zurücksetzen|passwort ändern|sign[- ]?in (attempt|code|alert)|new sign[- ]?in|anmeldecode|"
        + "neue anmeldung|login code|one[- ]time (pass)?code|einmalcode|einmalpasswort|two[- ]factor|zwei[- ]faktor|2fa|\\botp\\b|"
        + "authentication code|sicherheitscode|security code|confirm your (email|account)|magic link|activate your account|"
        + "kontoaktivierung|konto aktivieren|e-mail-adresse bestätigen|verify (your )?e-?mail")
    private static let inviteWords = regex("^(invitation|einladung|updated invitation|aktualisierte einladung|canceled|abgesagt|accepted|angenommen|declined|abgelehnt)( event)?:")
    private static let shippingWords = regex(
        "shipped|has been dispatched|out for delivery|tracking (number|code)|track your (package|order|parcel)|versandt|versendet|"
        + "sendungsverfolgung|sendungsnummer|zustellung|paket|parcel|your package|delivery (update|status)|lieferung|dhl|\\bdpd\\b|hermes|\\bgls\\b")
    private static let receiptWords = regex(
        "receipt|invoice|rechnung|quittung|beleg|order confirm|bestellbest[aä]tigung|your order|ihre bestellung|deine bestellung|"
        + "payment (received|confirmation)|zahlungsbest[aä]tigung|zahlungseingang|subscription renew|abonnement|kaufbest[aä]tigung|purchase")
    private static let notificationSender = regex(
        "no-?reply|do-?not-?reply|notifications?@|notify@|mailer-daemon|alerts?@|info@|news@|updates?@|"
        + "@(notifications?|notify|mailer|bounces?|news|newsletters?|marketing|alerts?|em|e)\\.")

    /// One category per message, most specific first.
    static func category(subject: String, sender: String, headers: [String: String], hasCalendar: Bool, body: String) -> String {
        let head = subject + "\n" + body.prefix(600)
        if matches(securityWords, head) { return "security" }
        if hasCalendar || matches(inviteWords, subject) { return "invite" }
        if matches(shippingWords, subject) { return "shipping" }
        if matches(receiptWords, subject) { return "receipt" }
        let precedence = headers["precedence"]?.lowercased() ?? ""
        if headers["list-unsubscribe"] != nil || headers["list-id"] != nil || precedence == "bulk" || precedence == "list" { return "newsletter" }
        if matches(notificationSender, sender) || headers["auto-submitted"].map({ $0.lowercased() != "no" }) == true { return "notification" }
        return "personal"
    }

    /// Senders nobody replies to.
    static func isAutomated(_ sender: String) -> Bool { matches(notificationSender, sender) }

    private static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    // MARK: Quoted history

    private static let quoteHeader = try! NSRegularExpression(pattern:
        "^(on .{3,200} wrote:|am .{3,200} schrieb .{0,200}:|le .{3,200} a écrit :|-{2,} ?(original message|ursprüngliche nachricht|forwarded message|weitergeleitete nachricht) ?-{2,}|"
        + "(from|von): .+\\n(sent|gesendet|date|datum): )", options: [.caseInsensitive, .anchorsMatchLines])

    /// Drops the quoted earlier messages from a reply: "> " lines and everything after
    /// an "On … wrote:" / "Am … schrieb …:" / "--- Original Message ---" header.
    static func stripQuoted(_ text: String) -> (text: String, stripped: Bool) {
        let ns = text as NSString
        var cut = ns.length
        if let m = quoteHeader.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
            // Only line starts count.
            let lineStart = m.range.location == 0 || ns.character(at: m.range.location - 1) == 10
            if lineStart && m.range.location > 0 { cut = m.range.location }
        }
        var kept = ns.substring(to: cut)
        let lines = kept.components(separatedBy: "\n")
        let unquoted = lines.filter { !$0.hasPrefix(">") }
        let stripped = cut < ns.length || unquoted.count < lines.count
        kept = unquoted.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (kept.isEmpty ? text : kept, stripped && !kept.isEmpty)
    }

    // MARK: Extraction

    static let extractKinds = ["links", "dates", "phones", "addresses", "amounts", "tracking", "codes"]

    private static let amountRegex = regex(
        "(?:[€$£]|EUR|USD|CHF|GBP)\\s?\\d{1,3}(?:[.,\\s]\\d{3})*(?:[.,]\\d{2})?|\\d{1,3}(?:[.,\\s]\\d{3})*(?:[.,]\\d{2})?\\s?(?:€|EUR|USD|CHF|\\$|£)")
    private static let trackingRegex = regex(
        "\\b(1Z[0-9A-Z]{16}|JJD\\d{16,20}|00\\d{18}|\\d{12,14}|[A-Z]{2}\\d{9}[A-Z]{2})\\b")
    private static let codeRegex = try! NSRegularExpression(pattern: "(?<![\\w.,:/+-])(?<!\\d )(\\d{3}[- ]\\d{3}|\\d{4,8}|(?=[A-Z0-9]{6,8}\\b)(?=[A-Z]*\\d)[A-Z0-9]{6,8})(?![\\w,:/-]|\\.\\d)")
    private static let codeContext = regex("code|pin|otp|passcode|verification|bestätigung|einmal|sicherheits|anmelde|token|kennwort")

    static func extract(_ text: String, kinds: [String]) -> [String: Any] {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        var out: [String: Any] = [:]
        var types: NSTextCheckingResult.CheckingType = []
        if kinds.contains("links") { types.insert(.link) }
        if kinds.contains("dates") { types.insert(.date) }
        if kinds.contains("phones") { types.insert(.phoneNumber) }
        if kinds.contains("addresses") { types.insert(.address) }
        if !types.isEmpty, let detector = try? NSDataDetector(types: types.rawValue) {
            var links: [String] = [], dates: [[String: Any]] = [], phones: [String] = [], addresses: [String] = []
            for m in detector.matches(in: text, range: all) {
                switch m.resultType {
                case .link:
                    if let url = m.url?.absoluteString, !url.hasPrefix("mailto:") { links.append(url) }
                case .date:
                    if let d = m.date { dates.append(["text": ns.substring(with: m.range), "date": AppleData.iso(d)]) }
                case .phoneNumber:
                    if let p = m.phoneNumber { phones.append(p) }
                case .address:
                    addresses.append(ns.substring(with: m.range).replacingOccurrences(of: "\n", with: ", "))
                default: break
                }
            }
            if kinds.contains("links") { out["links"] = unique(links).prefix(50).map { $0 } }
            if kinds.contains("dates") { out["dates"] = Array(dates.prefix(30)) }
            if kinds.contains("phones") { out["phones"] = unique(phones) }
            if kinds.contains("addresses") { out["addresses"] = unique(addresses) }
        }
        if kinds.contains("amounts") {
            out["amounts"] = unique(amountRegex.matches(in: text, range: all).map { ns.substring(with: $0.range) }).prefix(30).map { $0 }
        }
        if kinds.contains("tracking") {
            out["tracking"] = unique(trackingRegex.matches(in: text, range: all).map { ns.substring(with: $0.range) }).prefix(20).map { $0 }
        }
        if kinds.contains("codes") { out["codes"] = codes(in: text) }
        return out
    }

    /// One-time codes: short digit (or digit+capital) tokens near words like "code" or "PIN".
    static func codes(in text: String) -> [String] {
        let ns = text as NSString
        var found: [String] = []
        for m in codeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let window = NSRange(location: max(0, m.range.location - 120), length: min(ns.length - max(0, m.range.location - 120), m.range.length + 240))
            guard matches(codeContext, ns.substring(with: window)) else { continue }
            let code = ns.substring(with: m.range)
            // Years and times aren't codes.
            if let n = Int(code), (1900...2100).contains(n) { continue }
            found.append(code)
        }
        return unique(found)
    }

    /// Replaces one-time codes with "[code hidden]" (security mail without --mail-codes).
    static func redactCodes(_ text: String) -> String {
        var out = text
        for code in codes(in: text) { out = out.replacingOccurrences(of: code, with: "[code hidden]") }
        return out
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    // MARK: Addresses

    /// "Name <a@b.c>" → "a@b.c" (lowercased)
    static func address(_ s: String) -> String {
        if let lt = s.lastIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt {
            return s[s.index(after: lt)..<gt].trimmingCharacters(in: .whitespaces).lowercased()
        }
        return s.trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func domain(_ address: String) -> String {
        address.split(separator: "@").last.map(String.init)?.lowercased() ?? ""
    }
}
