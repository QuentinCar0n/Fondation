import Foundation

// [CORE-1] What an approval asks, in plain words, for the card header and the notification:
// "Run a command", "Edit 3 files", "Read a file". Pure, shared by the Mac, iOS and the extensions.
// The risk line is the only amber on an open card, and only when the request is destructive or
// reaches outside the project (system folders, credentials).

public struct ApprovalSummary: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case command, fileEdit, fileRead, other
    }

    public enum Risk: String, Equatable, Sendable {
        /// Deletes, overwrites or force-pushes: cannot be undone.
        case destructive
        /// Touches system folders or credentials outside the project.
        case outsideWorkspace

        /// The amber line under the target.
        public var label: String {
            switch self {
            case .destructive: "Can't be undone"
            case .outsideWorkspace: "Outside the project folder"
            }
        }

        public var systemImage: String { "exclamationmark.triangle.fill" }
    }

    public let kind: Kind
    /// One line of plain words: "Run a command", "Edit 3 files", or the request's own title.
    public let headline: String
    /// SF Symbol drawn before the headline.
    public let systemImage: String
    /// The provider's title, when it says more than the headline. Nil otherwise.
    public let subtitle: String?
    public let risk: Risk?

    public init(kind: Kind, headline: String, systemImage: String, subtitle: String?, risk: Risk?) {
        self.kind = kind
        self.headline = headline
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.risk = risk
    }

    /// Summary of a thread approval from its title, its command and its path.
    public static func of(title: String?, command: String?, path: String? = nil) -> ApprovalSummary {
        let title = clean(title)
        let command = clean(command)
        let path = clean(path)
        let kind = kind(title: title, command: command, path: path)
        let count = kind == .fileEdit || kind == .fileRead ? fileCount(path ?? command) : 0
        let headline: String
        let symbol: String
        switch kind {
        case .command:
            headline = "Run a command"
            symbol = "terminal"
        case .fileEdit:
            headline = count > 1 ? "Edit \(count) files" : "Edit a file"
            symbol = "square.and.pencil"
        case .fileRead:
            headline = count > 1 ? "Read \(count) files" : "Read a file"
            symbol = "doc.text.magnifyingglass"
        case .other:
            headline = title ?? "Allow an action"
            symbol = "wrench.and.screwdriver"
        }
        let subtitle: String? = {
            guard let title, kind != .other, title != command, title != path else { return nil }
            return isGeneric(title, kind: kind) ? nil : title
        }()
        return ApprovalSummary(kind: kind, headline: headline, systemImage: symbol, subtitle: subtitle,
                               risk: risk(command: command, path: path))
    }

    // MARK: - Rules

    static func kind(title: String?, command: String?, path: String?) -> Kind {
        let t = (title ?? "").lowercased()
        let reads = ["read", "lire", "lecture", "view file", "open file"].contains { t.contains($0) }
        let edits = ["file", "fichier", "edit", "write", "patch", "modif", "apply", "create"].contains { t.contains($0) }
        if path != nil { return reads && !t.contains("write") ? .fileRead : .fileEdit }
        if command != nil {
            if reads && t.contains("file") { return .fileRead }
            if edits && !t.contains("command") && !t.contains("commande") && !t.contains("shell") && looksLikePaths(command!) {
                return .fileEdit
            }
            return .command
        }
        if reads { return .fileRead }
        if edits { return .fileEdit }
        return .other
    }

    /// A short title that only restates the kind ("Exécuter la commande shell", "Edit file").
    static func isGeneric(_ title: String, kind: Kind) -> Bool {
        guard title.count <= 32 else { return false }
        let t = title.lowercased()
        let words: [String]
        switch kind {
        case .command: words = ["command", "commande", "shell", "bash", "exec", "run", "terminal"]
        case .fileEdit: words = ["file", "fichier", "edit", "write", "patch", "modif", "apply", "change"]
        case .fileRead: words = ["read", "lire", "lecture", "file", "fichier"]
        case .other: return false
        }
        return words.contains { t.contains($0) }
    }

    /// Paths listed one per line (or a single path): their number.
    static func fileCount(_ text: String?) -> Int {
        guard let text else { return 0 }
        return text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    static func looksLikePaths(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).allSatisfy { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            return !s.contains(" ") && (s.contains("/") || s.contains("."))
        }
    }

    static let destructivePatterns: [String] = [
        #"(^|[\s;&|(])rm\s+(-[a-z]*[rf][a-z]*\s|--recursive|--force)"#,
        #"git\s+push\b[^\n;&|]*(\s--force\b|\s-f\b|\s--force-with-lease\b|\s\+)"#,
        #"git\s+reset\s+--hard"#,
        #"git\s+clean\s+-[a-z]*f"#,
        #"git\s+branch\s+-D\b"#,
        #"git\s+checkout\s+--\s"#,
        #"(^|[\s;&|(])sudo\s"#,
        #"(^|[\s;&|(])mkfs"#,
        #"(^|[\s;&|(])dd\s+[^\n]*of="#,
        #"\b(drop|truncate)\s+(table|database|schema)\b"#,
        #"(^|[\s;&|(])(chmod|chown)\s+-R\b"#,
        #"(^|[\s;&|(])(shred|wipefs)\s"#,
        #">\s*/dev/(sd|disk|nvme)"#,
    ]

    static let outsidePatterns: [String] = [
        #"(^|[\s'"=:>])/(etc|usr|bin|sbin|System|Library|private|var|opt|boot|dev)/"#,
        #"(^|[\s'"=:>])~/\.(ssh|aws|gnupg|config|kube|docker|netrc|npmrc)"#,
        #"(^|[\s'"=:>])~/Library/"#,
    ]

    /// The risk the card shows in amber. Destructive wins over outside the project.
    public static func risk(command: String?, path: String?) -> Risk? {
        let text = [command, path].compactMap { $0 }.joined(separator: "\n")
        guard !text.isEmpty else { return nil }
        if destructivePatterns.contains(where: { matches(text, $0, caseInsensitive: !$0.contains("-D")) }) { return .destructive }
        if outsidePatterns.contains(where: { matches(text, $0, caseInsensitive: false) }) { return .outsideWorkspace }
        return nil
    }

    private static func matches(_ text: String, _ pattern: String, caseInsensitive: Bool) -> Bool {
        var options: String.CompareOptions = [.regularExpression]
        if caseInsensitive { options.insert(.caseInsensitive) }
        return text.range(of: pattern, options: options) != nil
    }

    private static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
