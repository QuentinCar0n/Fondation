import Foundation

// [CORE-1] What an approval asks, for the card, the notification, the Live Activity and Shortcuts.
// The title of the request is shown in its own words. Only the few titles Fondation writes itself read as
// plain words ("Edit files" is "Edit 3 files"); no word inside another title is read. Pure, shared by the
// Mac, iOS and the extensions. The risk line is the only amber on an open card, and only when the request
// is destructive or reaches outside the project (system folders, credentials).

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
    /// The title of the request, in its words, or the plain words of a title Fondation writes.
    public let headline: String
    /// SF Symbol drawn before the headline.
    public let systemImage: String
    /// A title too long for the headline, whole: the card shows it in a box.
    public let request: String?
    /// The request names nothing to run or change: the card says so.
    public let givesNoDetail: Bool
    public let risk: Risk?

    public init(kind: Kind, headline: String, systemImage: String, request: String? = nil, givesNoDetail: Bool = false, risk: Risk?) {
        self.kind = kind
        self.headline = headline
        self.systemImage = systemImage
        self.request = request
        self.givesNoDetail = givesNoDetail
        self.risk = risk
    }

    /// Said on a card with nothing else to show.
    public static let noDetail = "The request gives no detail."
    /// The headline when the title is not one.
    static let action = "Allow an action"
    /// A longer title goes in a box, with "Show all".
    static let headlineMax = 120

    /// Titles Fondation writes for the tools it knows, whole and exact.
    private static let ownTitles: [String: Kind] = [
        "run command": .command, "run a command": .command,
        "edit file": .fileEdit, "edit files": .fileEdit, "write file": .fileEdit,
        "read file": .fileRead, "read files": .fileRead,
    ]
    /// Titles that stand for a missing one.
    private static let emptyTitles: Set<String> = ["allow tool call", "approval"]

    /// Summary of a thread approval from its title, its command and its path.
    public static func of(title: String?, command: String?, path: String? = nil) -> ApprovalSummary {
        let (title, target) = parts(title: title, command: command, path: path)
        let risk = Self.risk(command: target ?? title, path: nil)
        let own = title.flatMap { ownTitles[$0.lowercased()] }
        if let own, let title, let target {
            return ApprovalSummary(kind: own, headline: plainWords(own, title: title, target: target), systemImage: symbol(own), risk: risk)
        }
        let fits = title.map { $0.count <= headlineMax && !$0.contains(where: \.isNewline) } ?? false
        // One word is the name of a tool: it does not say what the tool does.
        let named = own == nil && title?.contains(where: \.isWhitespace) == true
        return ApprovalSummary(kind: .other, headline: fits ? title ?? action : action, systemImage: symbol(.other),
                               request: fits ? nil : title, givesNoDetail: target == nil && !named, risk: risk)
    }

    /// The whole request in one text, for a place with no headline: what was asked, then what it is about.
    public static func text(title: String?, command: String?, path: String? = nil) -> String? {
        let (title, target) = parts(title: title, command: command, path: path)
        guard let target else { return title }
        guard let title, ownTitles[title.lowercased()] == nil else { return target }
        return "\(title): \(target)"
    }

    /// The start of a text, with "…" when there is more: its first lines, `max` characters at most.
    public static func cut(_ text: String, max: Int, lines: Int = 1) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var left = lines
        let start = text.prefix { character in
            if character.isNewline { left -= 1 }
            return left > 0
        }
        let shown = start.trimmingCharacters(in: .whitespacesAndNewlines)
        return shown.count > max || shown.count < text.count ? String(shown.prefix(max - 1)) + "…" : shown
    }

    // MARK: - Rules

    /// The title when it says something of its own, and what the request is about.
    private static func parts(title: String?, command: String?, path: String?) -> (title: String?, target: String?) {
        let target = clean(command) ?? clean(path)
        let title = clean(title).flatMap { emptyTitles.contains($0.lowercased()) || $0 == target ? nil : $0 }
        return (title, target)
    }

    private static func symbol(_ kind: Kind) -> String {
        switch kind {
        case .command: "terminal"
        case .fileEdit: "square.and.pencil"
        case .fileRead: "doc.text.magnifyingglass"
        case .other: "wrench.and.screwdriver"
        }
    }

    private static func plainWords(_ kind: Kind, title: String, target: String) -> String {
        let count = fileCount(target)
        switch kind {
        case .command: return "Run a command"
        case .fileEdit where title.lowercased().hasPrefix("write"): return "Write a file"
        case .fileEdit: return count == 0 ? "Edit files" : count == 1 ? "Edit a file" : "Edit \(count) files"
        case .fileRead: return count == 0 ? "Read files" : count == 1 ? "Read a file" : "Read \(count) files"
        case .other: return title
        }
    }

    /// Paths listed one per line: their number. The reason after an empty line is not one, nor is a folder to open.
    static func fileCount(_ text: String) -> Int {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .prefix { !$0.allSatisfy(\.isWhitespace) }
            .filter { !$0.hasPrefix("Write access under ") }.count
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

/// A request as a small place shows it. "Allow" is offered there only when the request is whole in it.
public struct ApprovalExcerpt: Equatable, Sendable {
    public let text: String
    public let isWhole: Bool

    /// How much a place holds: characters, then lines.
    public struct Room: Sendable {
        let characters: Int
        let lines: Int
        /// The turn Live Activity and the status line.
        public static let activity = Room(characters: 60, lines: 1)
        /// The body of a notification.
        public static let notification = Room(characters: 150, lines: 4)
        /// What Shortcuts and Siri ask to confirm.
        public static let shortcut = Room(characters: 600, lines: 12)
    }

    /// - detailed: false when the request does not say what runs or changes.
    public init(_ request: String, room: Room, detailed: Bool = true) {
        text = ApprovalSummary.cut(request, max: room.characters, lines: room.lines)
        isWhole = detailed && !text.isEmpty && text == request.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init?(title: String?, command: String?, path: String? = nil, room: Room) {
        guard let request = ApprovalSummary.text(title: title, command: command, path: path) else { return nil }
        self.init(request, room: room, detailed: !ApprovalSummary.of(title: title, command: command, path: path).givesNoDetail)
    }
}
