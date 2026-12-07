import Foundation

/// Just enough MIME to turn a stored email into searchable plain text: multipart walking,
/// base64 / quoted-printable, charsets, and HTML-to-text for mail without a text part.
enum MIME {
    /// Mail's .emlx files: a byte count on the first line, the raw RFC 822 message, then a plist.
    static func emlxMessage(_ data: Data) -> Data? {
        guard let newline = data.firstIndex(of: 0x0A),
              let count = Int(String(decoding: data[data.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .whitespaces))
        else { return nil }
        let start = data.index(after: newline)
        let end = min(data.endIndex, start + count)
        return data[start..<end]
    }

    struct Attachment {
        let name: String
        let mimeType: String
        let bytes: Int
        /// Decoded content; only kept when parse(keepAttachments:) asks for it.
        let data: Data?
    }

    struct Parsed {
        var headers: [String: String] = [:]
        var plain: [String] = []
        var html: [String] = []
        var hasCalendar = false
        var attachments: [Attachment] = []

        /// The text/plain parts, or the HTML converted to text (hidden elements removed).
        func text(limit: Int = 200_000) -> String {
            let raw = !plain.isEmpty ? plain.joined(separator: "\n\n") : html.map(MIME.htmlToText).joined(separator: "\n\n")
            let clean = MIME.removeInvisible(raw)
            return clean.count > limit ? String(clean.prefix(limit)) : clean
        }
    }

    static func parse(_ message: Data, keepAttachments: Bool = false) -> Parsed {
        var out = Parsed()
        out.headers = split(message).headers
        collect(message, into: &out, keep: keepAttachments, depth: 0)
        return out
    }

    /// Plain text of a message: its text/plain parts, or its HTML converted to text.
    static func text(of message: Data, limit: Int = 200_000) -> String {
        parse(message).text(limit: limit)
    }

    private static func collect(_ part: Data, into out: inout Parsed, keep: Bool, depth: Int) {
        guard depth < 10 else { return }
        let (headers, body) = split(part)
        let (type, params) = contentType(headers["content-type"])
        let disposition = contentType(headers["content-disposition"])
        let filename = disposition.params["filename"] ?? params["name"]

        if type.hasPrefix("multipart/"), let boundary = params["boundary"] {
            let parts = multipartBodies(body, boundary: boundary)
            if type == "multipart/alternative" {
                // Prefer the plain-text alternative, but take HTML if that's all there is.
                var sub = Parsed()
                for p in parts { collect(p, into: &sub, keep: keep, depth: depth + 1) }
                if !sub.plain.isEmpty { out.plain += sub.plain } else { out.html += sub.html }
                out.hasCalendar = out.hasCalendar || sub.hasCalendar
                out.attachments += sub.attachments
            } else {
                for p in parts { collect(p, into: &out, keep: keep, depth: depth + 1) }
            }
            return
        }
        if type == "message/rfc822" {
            collect(body, into: &out, keep: keep, depth: depth + 1)
            return
        }
        if type == "text/calendar" { out.hasCalendar = true }
        let isText = type.isEmpty || type == "text/plain" || type == "text/html"
        let isAttachment = disposition.type == "attachment" || !isText
        // Images referenced from the HTML (cid:) are layout, not attachments.
        if isAttachment, disposition.type != "attachment", headers["content-id"] != nil, !type.hasPrefix("application/") { return }
        if isAttachment {
            let decoded = decodeTransfer(body, encoding: headers["content-transfer-encoding"])
            let name = decodeWords(filename ?? "attachment")
            // Inline images without a name are layout, not attachments.
            if filename != nil || disposition.type == "attachment" {
                out.attachments.append(Attachment(name: name, mimeType: type.isEmpty ? "application/octet-stream" : type,
                                                  bytes: decoded.count, data: keep ? decoded : nil))
            }
            return
        }
        guard type == "text/plain" || type == "text/html" || type.isEmpty else { return }
        let decoded = decodeTransfer(body, encoding: headers["content-transfer-encoding"])
        let string = decodeCharset(decoded, charset: params["charset"])
        // Some senders label HTML as text/plain.
        let looksHTML = type != "text/html" && string.prefix(400).range(of: "<(html|body|div|table|!doctype|p|br|a\\s+href)\\b", options: [.regularExpression, .caseInsensitive]) != nil
        if type == "text/html" || looksHTML { out.html.append(string) } else { out.plain.append(string) }
    }

    /// RFC 2047 encoded words in headers: =?utf-8?B?...?= and =?iso-8859-1?Q?...?=
    static func decodeWords(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        let regex = try! NSRegularExpression(pattern: "=\\?([^?]+)\\?([bBqQ])\\?([^?]*)\\?=(\\s+(?==\\?))?")
        let ns = value as NSString
        var out = "", last = 0
        for m in regex.matches(in: value, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let charset = ns.substring(with: m.range(at: 1)), enc = ns.substring(with: m.range(at: 2)).lowercased()
            let text = ns.substring(with: m.range(at: 3))
            let data: Data
            if enc == "b" {
                data = Data(base64Encoded: text, options: .ignoreUnknownCharacters) ?? Data(text.utf8)
            } else {
                data = decodeTransfer(Data(text.replacingOccurrences(of: "_", with: " ").utf8), encoding: "quoted-printable")
            }
            out += decodeCharset(data, charset: charset)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    /// Zero-width, bidi-control and soft-hyphen characters: invisible to people, readable by models.
    static func removeInvisible(_ s: String) -> String {
        s.replacingOccurrences(of: "[\u{200B}-\u{200F}\u{202A}-\u{202E}\u{2060}-\u{2064}\u{2066}-\u{2069}\u{FEFF}\u{00AD}\u{034F}\u{FFFC}]",
                               with: "", options: .regularExpression)
    }

    // MARK: Headers

    /// Splits headers from the body; header names are lowercased and folded lines joined.
    static func split(_ data: Data) -> (headers: [String: String], body: Data) {
        let bytes = [UInt8](data)
        var end = bytes.count, bodyStart = bytes.count
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0A {
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { end = i; bodyStart = i + 2; break }
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A { end = i; bodyStart = i + 3; break }
            }
            i += 1
        }
        let headerText = String(decoding: bytes[0..<end], as: UTF8.self)
        var headers: [String: String] = [:]
        var current: (String, String)?
        // Foundation's split works on UTF-16, so it also breaks "\r\n" (one Character in Swift).
        for rawLine in headerText.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if let first = line.first, first == " " || first == "\t", current != nil {
                current!.1 += " " + line.trimmingCharacters(in: .whitespaces)
                continue
            }
            if let (k, v) = current, headers[k] == nil { headers[k] = v }
            guard let colon = line.firstIndex(of: ":") else { current = nil; continue }
            current = (line[..<colon].lowercased().trimmingCharacters(in: .whitespaces),
                       String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
        }
        if let (k, v) = current, headers[k] == nil { headers[k] = v }
        return (headers, Data(bytes[min(bodyStart, bytes.count)...]))
    }

    static func contentType(_ value: String?) -> (type: String, params: [String: String]) {
        guard let value else { return ("", [:]) }
        let pieces = value.split(separator: ";")
        let type = pieces.first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        var params: [String: String] = [:]
        for piece in pieces.dropFirst() {
            guard let eq = piece.firstIndex(of: "=") else { continue }
            let key = piece[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var val = piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\""), val.hasSuffix("\""), val.count >= 2 { val = String(val.dropFirst().dropLast()) }
            params[key] = val
        }
        return (type, params)
    }

    // MARK: Bodies

    private static func multipartBodies(_ body: Data, boundary: String) -> [Data] {
        let bytes = [UInt8](body)
        let marker = [UInt8](("--" + boundary).utf8)
        var parts: [Data] = []
        var partStart: Int?
        var i = 0
        // Boundaries start at the beginning of a line.
        while i <= bytes.count - marker.count {
            let atLineStart = i == 0 || bytes[i - 1] == 0x0A
            if atLineStart, bytes[i] == 0x2D, Array(bytes[i..<i + marker.count]) == marker {
                if let s = partStart {
                    var e = i
                    if e > s, bytes[e - 1] == 0x0A { e -= 1 }
                    if e > s, bytes[e - 1] == 0x0D { e -= 1 }
                    parts.append(Data(bytes[s..<max(s, e)]))
                }
                let after = i + marker.count
                if after + 1 < bytes.count, bytes[after] == 0x2D, bytes[after + 1] == 0x2D { return parts }
                var j = after
                while j < bytes.count, bytes[j] != 0x0A { j += 1 }
                partStart = min(j + 1, bytes.count)
                i = partStart!
                continue
            }
            i += 1
        }
        if let s = partStart, s < bytes.count { parts.append(Data(bytes[s...])) }
        return parts
    }

    static func decodeTransfer(_ body: Data, encoding: String?) -> Data {
        switch encoding?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64":
            return Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? body
        case "quoted-printable":
            return quotedPrintable(body)
        default:
            return body
        }
    }

    private static func quotedPrintable(_ body: Data) -> Data {
        let bytes = [UInt8](body)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 0x30...0x39: return b - 0x30
            case 0x41...0x46: return b - 0x37
            case 0x61...0x66: return b - 0x57
            default: return nil
            }
        }
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x3D {  // "="
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { i += 2; continue }  // soft line break
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A { i += 3; continue }
                if i + 2 < bytes.count, let h = hex(bytes[i + 1]), let l = hex(bytes[i + 2]) {
                    out.append(h << 4 | l); i += 3; continue
                }
            }
            out.append(b); i += 1
        }
        return Data(out)
    }

    static func decodeCharset(_ data: Data, charset: String?) -> String {
        if let charset {
            let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cf != kCFStringEncodingInvalidId {
                let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let s = String(data: data, encoding: enc) { return s }
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    // MARK: HTML

    static func htmlToText(_ html: String) -> String {
        var s = html
        // Hidden text is a known prompt-injection trick (white-on-white, display:none, zero size).
        let hidden = "(?is)<(\\w+)\\b[^>]*style\\s*=\\s*[\"'][^\"']*(display\\s*:\\s*none|visibility\\s*:\\s*hidden|font-size\\s*:\\s*0(px|pt|em|%)?\\s*[;\"']|opacity\\s*:\\s*0(\\.0+)?\\s*[;\"']|max-height\\s*:\\s*0(px)?\\s*[;\"'])[^>]*>.*?</\\1>"
        for pattern in ["(?is)<(style|script|head|title)[^>]*>.*?</\\1>", "(?s)<!--.*?-->", hidden, "(?is)<(\\w+)\\b[^>]*\\shidden(\\s|=|>)[^>]*>.*?</\\1>"] {
            s = s.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: "(?i)<br\\s*/?>|</(p|div|tr|li|h[1-6])>", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        s = decodeEntities(s)
        s = s.replacingOccurrences(of: "[ \t\u{00A0}]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s*\n\\s*(\n\\s*)+", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let entities: [String: String] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "zwnj": "", "zwj": "",
        "auml": "ä", "ouml": "ö", "uuml": "ü", "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "szlig": "ß",
        "eacute": "é", "egrave": "è", "euro": "€", "copy": "©", "reg": "®", "hellip": "…",
        "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•",
    ]

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let regex = try! NSRegularExpression(pattern: "&(#x?[0-9a-fA-F]+|[a-zA-Z]+);")
        let ns = s as NSString
        var out = "", last = 0
        for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let name = ns.substring(with: m.range(at: 1))
            var replacement: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                replacement = entities[name]
            }
            out += replacement ?? ns.substring(with: m.range)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }
}
