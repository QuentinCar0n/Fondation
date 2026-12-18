import Foundation

// Help and support, shared by the Mac and iOS apps: where help lives, who to write to, and the
// summary added to the "Export diagnostics" zip (DiagnosticsExport, OPS2) that "Report a problem"
// attaches. Redaction is DiagnosticsExport's own (DiagnosticsRedaction). Nothing here sends
// anything: the apps hand the zip to Mail (or a share sheet) and the user decides.

/// Support contact points. OWNER: replace the three placeholders below before shipping. While a
/// value still ends in `.invalid`, the apps hide what depends on it (no dead link, no bounce).
public enum FondationSupport {
    /// Address "Report a problem" and "Contact support" write to. OWNER: fill in.
    public static let email = "support@fondation-support.invalid"
    /// Support page (contact form, status). OWNER: fill in.
    public static let supportURL = URL(string: "https://fondation-support.invalid/support")!
    /// Online help, the published copy of `docs/help/`. OWNER: fill in.
    public static let helpURL = URL(string: "https://fondation-support.invalid/help")!

    /// Reserved TLD used by the placeholders (RFC 2606).
    static let placeholderSuffix = ".invalid"

    public static var isEmailConfigured: Bool { isConfigured(email: email) }
    public static var isSupportURLConfigured: Bool { isConfigured(url: supportURL) }
    public static var isHelpURLConfigured: Bool { isConfigured(url: helpURL) }

    static func isConfigured(email: String) -> Bool {
        let e = email.trimmingCharacters(in: .whitespaces).lowercased()
        return e.contains("@") && !e.hasSuffix(placeholderSuffix)
    }

    static func isConfigured(url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        return !host.hasSuffix(placeholderSuffix)
    }

    /// Subject of a problem report: app, platform and version, so the support inbox sorts itself.
    public static func reportSubject(platform: String, version: String) -> String {
        "Fondation problem report (\(platform) \(version))"
    }

    /// Body written above the attachment. The user types what happened in the blank lines.
    public static let reportBodyTemplate = """
    What happened:


    What you expected:


    Steps to reproduce (if you know them):


    The attached diagnostics file was made on this device. Tokens, keys, passwords, email \
    addresses and your user name were removed. Open it before sending if you want.
    """

    /// `mailto:` link for the support address with subject and body. Nil while the address is a
    /// placeholder. A `mailto:` link cannot carry an attachment: callers that can attach use
    /// Mail (Mac) or the mail composer (iOS) and fall back to this.
    public static func mailtoURL(subject: String, body: String, to address: String = email) -> URL? {
        guard isConfigured(email: address) else { return nil }
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = address
        c.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        // URLComponents leaves "+" alone, which some mail apps read as a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url
    }
}

// MARK: - Report

/// Plain-text summary added to the diagnostics zip of a problem report (`support-summary.txt`).
/// Sections are added by the app that knows them (versions, daemon health, agents). The zip
/// (`DiagnosticsExport.makeZip`) redacts it with every other attachment.
public struct SupportDiagnosticsReport: Sendable, Equatable {
    public struct Section: Sendable, Equatable {
        public let title: String
        public let lines: [String]
        public init(_ title: String, _ lines: [String]) {
            self.title = title
            self.lines = lines
        }
    }

    public let platform: String
    public let createdAt: Date
    public private(set) var sections: [Section] = []

    public init(platform: String, createdAt: Date = Date()) {
        self.platform = platform
        self.createdAt = createdAt
    }

    public mutating func add(_ title: String, _ lines: [String]) {
        sections.append(Section(title, lines))
    }

    /// `key: value` lines, nil values shown as "unknown".
    public mutating func add(_ title: String, pairs: [(String, String?)]) {
        add(title, pairs.map { "\($0.0): \($0.1 ?? "unknown")" })
    }

    /// Lines of the daemon summary, the same on both platforms.
    public static func daemonLines(connected: Bool, report: DiagnosticsReport?, lastError: String?) -> [String] {
        var out = ["connected: \(connected ? "yes" : "no")"]
        if let r = report {
            out += [
                "memory: \(r.rssKb / 1024) MiB resident",
                "database: \(r.dbSizeBytes / 1024) KiB, \(r.totalEvents) events",
                "threads: \(r.totalThreads) total, \(r.activeThreads) active, \(r.settledThreads) settled",
                "terminals: \(r.openTerminals)",
                "schedules: \(r.activeSchedules)",
                "uptime: \(r.uptimeSecs / 60) min",
            ]
        } else {
            out.append("health report: not available")
        }
        if let e = lastError, !e.isEmpty { out.append("last error: \(e)") }
        return out
    }

    /// Lines of the agent CLIs the daemon found (Claude Code, Codex, ACP agents).
    public static func providerLines(_ providers: [ProviderInstanceStatus]) -> [String] {
        if providers.isEmpty { return ["none reported"] }
        return providers.map { p in
            let state = p.available ? "ready" : (p.authRequired.map { "needs sign in (\($0))" } ?? "not available")
            return "\(p.label) [\(p.driverKind)]: \(state)" + (p.version.map { ", version \($0)" } ?? "")
        }
    }

    /// The report as plain text, not redacted (the zip redacts it).
    public var text: String {
        var out = "Fondation support summary\nplatform: \(platform)\ncreated: \(ISO8601DateFormatter().string(from: createdAt))\n"
        for s in sections {
            out += "\n## \(s.title)\n"
            out += s.lines.isEmpty ? "(empty)\n" : s.lines.joined(separator: "\n") + "\n"
        }
        return out
    }

    public static let attachmentName = "support-summary.txt"

    public var attachment: DiagnosticsExport.Attachment { .init(name: Self.attachmentName, text: text) }

    /// The "Export diagnostics" zip with this summary in it, plus `extra` (daemon or log tails).
    public func makeZip(extra: [DiagnosticsExport.Attachment] = []) async throws -> URL {
        try await DiagnosticsExport.makeZip(attachments: [attachment] + extra, now: createdAt)
    }
}
