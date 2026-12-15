import Foundation

/// Request authentication. The daemon writes a fresh 64 hex token to
/// `~/Library/Application Support/Fondation/computer.token` (mode 0600) and sends it in every
/// socket request. Over stdio (`ProcessHelperClient`) the daemon sends an empty token: the
/// helper then runs with an expected token of `""`, which only that transport may choose.
public enum TokenAuth {
    /// Constant-time comparison: the time taken does not depend on where the strings differ.
    /// `expected == nil` (no token available) refuses everything; a missing `given` never
    /// matches.
    public static func matches(_ given: String?, expected: String?) -> Bool {
        guard let given, let expected else { return false }
        let a = Array(given.utf8)
        let b = Array(expected.utf8)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        let n = max(a.count, b.count)
        for i in 0..<n {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            diff |= x ^ y
        }
        return diff == 0
    }

    /// Reads the token file, trimmed. A missing, unreadable or empty file gives `nil`, so a
    /// socket server never falls back to the empty stdio token.
    public static func readTokenFile(at path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }
}
