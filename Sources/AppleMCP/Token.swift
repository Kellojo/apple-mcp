import Foundation
import Security

enum TokenStore {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/apple-mcp", isDirectory: true)
    }

    static var file: URL { directory.appendingPathComponent("token") }

    /// Returns the stored token, creating (or replacing, if `rotate`) one as needed.
    static func loadOrCreate(rotate: Bool) throws -> (token: String, created: Bool) {
        if !rotate,
           let existing = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 32 {
            return (existing, false)
        }
        let token = try generate()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        guard fm.createFile(atPath: file.path, contents: Data((token + "\n").utf8), attributes: [.posixPermissions: 0o600]) else {
            throw NSError(domain: "apple-mcp", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not write \(file.path)"])
        }
        return (token, true)
    }

    private static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw NSError(domain: "apple-mcp", code: 3, userInfo: [NSLocalizedDescriptionKey: "Random generation failed"])
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// For logs: first and last 4 characters only.
    static func masked(_ token: String) -> String {
        token.count > 12 ? "\(token.prefix(4))…\(token.suffix(4))" : "••••"
    }

    /// Constant-time comparison of the Authorization header against the token.
    static func authorize(header: String?, token: String) -> Bool {
        guard let header else { return false }
        let prefix = "bearer "
        guard header.count > prefix.count, header.lowercased().hasPrefix(prefix) else { return false }
        let presented = Array(header.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces).utf8)
        let expected = Array(token.utf8)
        guard presented.count == expected.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<expected.count { diff |= presented[i] ^ expected[i] }
        return diff == 0
    }
}
