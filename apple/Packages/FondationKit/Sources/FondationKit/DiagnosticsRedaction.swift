import Foundation

/// Redaction of every text that leaves the device in a diagnostics export or upload (OPS2).
///
/// Same rules as the daemon's `observability::scrub` (crates/fondation-remote/src/observability.rs)
/// so a report reads the same on both sides, plus what only a client report can contain:
/// - e-mail addresses;
/// - IP addresses (IPv4 and IPv6, loopback kept: it names no network or person);
/// - paths under the user's home (`/Users/<name>/...` becomes `~/...`), iOS app container ids;
/// - credentials: `Bearer x`, `token=x`, `"api_key": "x"`, long opaque strings;
/// - the user name itself wherever it appears.
public enum DiagnosticsRedaction {
    static let secretKeys: Set<String> = [
        "token", "access_token", "refresh_token", "code", "code_verifier", "client_secret", "secret",
        "password", "authorization", "api_key", "apikey", "key", "state", "cookie",
    ]

    /// Every rule, in order.
    public static func redact(_ text: String, homeDirectory: String = NSHomeDirectory(),
                              userName: String = NSUserName()) -> String {
        var s = redactEmails(text)
        s = redactIPAddresses(s)
        s = redactPaths(s, homeDirectory: homeDirectory, userName: userName)
        s = scrubSecrets(s)
        return s
    }

    /// `/Users/<name>` and the real home folder become `~`; the user name elsewhere becomes
    /// `<user>`; iOS container and device ids become `<id>`.
    public static func redactPaths(_ text: String, homeDirectory: String, userName: String) -> String {
        var s = text
        // A sandboxed app's NSHomeDirectory is its container: redact it first, then the real home.
        if !homeDirectory.isEmpty, homeDirectory != "/" {
            s = s.replacingOccurrences(of: homeDirectory, with: "~")
        }
        s = replace(#"/(?:Users|home)/[^/\s"'<>:]+"#, in: s, with: "~")
        s = replace(#"/private/var/mobile/Containers/(?:Data|Bundle|Shared)/(?:Application|AppGroup)/[0-9A-Fa-f-]{36}"#, in: s, with: "<container>")
        s = replace(#"/var/mobile/Containers/(?:Data|Bundle|Shared)/(?:Application|AppGroup)/[0-9A-Fa-f-]{36}"#, in: s, with: "<container>")
        s = replace(#"/Library/Developer/CoreSimulator/Devices/[0-9A-Fa-f-]{36}"#, in: s, with: "/Library/Developer/CoreSimulator/Devices/<id>")
        let name = userName.trimmingCharacters(in: .whitespaces)
        // Short or common names ("root", "admin") would mangle normal words: only real ones.
        if name.count >= 3, !["root", "admin", "user", "mobile"].contains(name.lowercased()) {
            s = replace("\\b" + NSRegularExpression.escapedPattern(for: name) + "\\b", in: s, with: "<user>", caseInsensitive: true)
        }
        return s
    }

    public static func redactEmails(_ text: String) -> String {
        replace(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, in: text, with: "<email>")
    }

    /// IPv4 and IPv6 addresses become `<ip>`, so a report never tells where the Mac, the phone or
    /// the relay sit on a network. Loopback (`127.x.x.x`, `::1`) stays: it is the same everywhere.
    public static func redactIPAddresses(_ text: String) -> String {
        let octet = "(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])"
        let v4 = "(?<![\\w.])(?!127\\.)\(octet)(?:\\.\(octet)){3}(?![\\w.])"
        let hex = "[0-9A-Fa-f]{1,4}"
        // Full form (eight groups) or compressed form (with `::`); a clock time (`12:30:45`) has
        // neither, and `::1` is loopback.
        let v6Full = "(?<![\\w:])(?:\(hex):){7}\(hex)(?:%\\w+)?(?![\\w:])"
        let v6Short = "(?<![\\w:])(?!::1(?![\\w:]))(?=[0-9A-Fa-f:]*[0-9A-Fa-f])(?:\(hex)(?::\(hex)){0,6})?::(?:\(hex)(?::\(hex)){0,6})?(?:%\\w+)?(?![\\w:])"
        var s = replace(v4, in: text, with: "<ip>")
        s = replace(v6Full, in: s, with: "<ip>")
        s = replace(v6Short, in: s, with: "<ip>")
        return s
    }

    /// Port of `observability::scrub`: removes anything that looks like a credential.
    public static func scrubSecrets(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { scrubLine(String($0)) }
            .joined(separator: "\n")
    }

    static func scrubLine(_ s: String) -> String {
        var out: [String] = []
        var redactNext = false
        for word in s.split(separator: " ", omittingEmptySubsequences: false).map(String.init) {
            if redactNext && !word.isEmpty {
                out.append("[redacted]")
                redactNext = false
                continue
            }
            let lower = word.lowercased()
            if lower == "bearer" || lower == "basic" {
                out.append(word)
                redactNext = true
                continue
            }
            let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: ":=")).trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
            if (word.hasSuffix(":") || word.hasSuffix("=")) && word.count > bare.count && secretKeys.contains(bare) {
                out.append(word)
                redactNext = true
                continue
            }
            let parts = word.split(separator: "&", omittingEmptySubsequences: false).map { scrubPair(String($0)) }
            let w = parts.joined(separator: "&")
            out.append(isOpaque(w) ? "[redacted]" : w)
        }
        return out.joined(separator: " ")
    }

    /// `key=value` or `key:value` with a secret key keeps the key and drops the value.
    static func scrubPair(_ p: String) -> String {
        // `=` first, like the daemon: `http://host:1/cb?code=x` splits at `code=`.
        guard let sep = p.firstIndex(of: "=") ?? p.firstIndex(of: ":") else { return p }
        let k = String(p[..<sep])
        let v = p[p.index(after: sep)...]
        guard !v.isEmpty else { return p }
        let key = (k.split(whereSeparator: { "?\"{,".contains($0) }).last.map(String.init) ?? k)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
        let secret = secretKeys.contains(key) || secretKeys.contains { key.hasSuffix("_" + $0) }
        return secret ? "\(k)\(p[sep])[redacted]" : p
    }

    static func isOpaque(_ w: String) -> Bool {
        guard w.count >= 32, !w.contains("/") else { return false }
        let allowed = w.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || "-_.+=".contains($0) }
        return allowed && w.contains(where: \.isNumber) && w.contains(where: \.isLetter)
    }

    private static func replace(_ pattern: String, in s: String, with template: String,
                                caseInsensitive: Bool = false) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : []) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                           withTemplate: NSRegularExpression.escapedTemplate(for: template))
    }
}
