import Foundation

// The actions Siri, Shortcuts, the Action button, the controls and `fondation://` links can ask of the
// app (#3). One value per action, with one address each: an App Intent, a control and a link that mean
// the same thing all become the same `ShortcutLink`, then the app runs it in one place.
//
// A link comes from anywhere (a web page, another app), so a link only opens and prepares: its text
// waits in the composer, and an approval opens the chat that asks. Sending and answering are App
// Intents only. The addresses are documented in docs/help/shortcuts.md.

public enum ShortcutLink: Equatable, Sendable {
    case newChat(NewChat)
    case chat(id: String, text: String?, dictate: Bool)
    case project(id: String)
    /// The newest chat of the worktree in this folder.
    case worktree(path: String)
    case pullRequest(number: UInt64, projectId: String?)
    /// The chat that waits for an answer, oldest request first.
    case approvals
    /// The paired Macs and their connection.
    case status
    case mac(id: String)
    case dictation(FondationDictationAction)

    public struct NewChat: Equatable, Sendable {
        public var projectId: String?
        /// Agent (provider instance) the draft starts with.
        public var agentId: String?
        public var macId: String?
        public var text: String?
        public var dictate: Bool

        public init(projectId: String? = nil, agentId: String? = nil, macId: String? = nil, text: String? = nil, dictate: Bool = false) {
            self.projectId = projectId
            self.agentId = agentId
            self.macId = macId
            self.text = text
            self.dictate = dictate
        }

        /// Nothing but "a new chat".
        public var isPlain: Bool { self == NewChat() }
    }

    public static let scheme = "fondation"
    /// A longer text is cut: a link is not a way to fill the composer without end.
    public static let maxText = 10_000
    static let maxId = 512

    // MARK: Reading

    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, let host = url.host?.lowercased(),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = parts.queryItems ?? []
        func value(_ name: String) -> String? {
            let v = items.first { $0.name == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return v?.isEmpty == false ? v : nil
        }
        func id(_ raw: String?) -> String? { raw.flatMap(Self.cleanId) }
        let path = url.pathComponents.filter { $0 != "/" }
        let text = value("text").map { String($0.prefix(Self.maxText)) }
        let dictate = ["1", "true", "yes"].contains(value("dictate")?.lowercased() ?? "")

        switch host {
        case "new":
            // `prompt`, `repo` and `pr` belong to prompt links, which show where the text came from.
            guard value("prompt") == nil, value("repo") == nil, value("pr") == nil else { return nil }
            self = .newChat(NewChat(projectId: id(value("project")), agentId: id(value("agent")), macId: id(value("mac")),
                                    text: text, dictate: dictate))
        case "thread":
            guard let tid = id(path.first) else { return nil }
            self = .chat(id: tid, text: text, dictate: dictate)
        case "project":
            guard let pid = id(path.first) else { return nil }
            self = .project(id: pid)
        case "worktree":
            guard let folder = value("path"), folder.hasPrefix("/"), folder.count <= 4096 else { return nil }
            self = .worktree(path: folder)
        case "pr":
            guard let raw = path.first, let number = UInt64(raw), number > 0 else { return nil }
            self = .pullRequest(number: number, projectId: id(value("project")))
        case "approvals": self = .approvals
        case "status": self = .status
        case "mac":
            guard let mid = id(path.first) else { return nil }
            self = .mac(id: mid)
        case "dictation":
            // No action: the tap on the dictation Live Activity, read by the app itself.
            guard let verb = path.first?.lowercased() else { return nil }
            if verb == "start" {
                self = .newChat(NewChat(projectId: id(value("project")), dictate: true))
            } else if let action = FondationDictationAction(rawValue: verb) {
                self = .dictation(action)
            } else {
                return nil
            }
        default: return nil
        }
    }

    /// An id made by the app or a daemon: short, one word, no path.
    static func cleanId(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.count <= maxId,
              !raw.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "/" }), raw != ".", raw != ".." else { return nil }
        return raw
    }

    // MARK: Writing

    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        var query: [(String, String?)] = []
        switch self {
        case .newChat(let n):
            c.host = "new"
            query = [("project", n.projectId), ("agent", n.agentId), ("mac", n.macId), ("text", n.text), ("dictate", n.dictate ? "1" : nil)]
        case .chat(let id, let text, let dictate):
            c.host = "thread"
            c.path = "/" + id
            query = [("text", text), ("dictate", dictate ? "1" : nil)]
        case .project(let id):
            c.host = "project"
            c.path = "/" + id
        case .worktree(let path):
            c.host = "worktree"
            query = [("path", path)]
        case .pullRequest(let number, let projectId):
            c.host = "pr"
            c.path = "/\(number)"
            query = [("project", projectId)]
        case .approvals: c.host = "approvals"
        case .status: c.host = "status"
        case .mac(let id):
            c.host = "mac"
            c.path = "/" + id
        case .dictation(let action):
            c.host = "dictation"
            c.path = "/" + action.rawValue
        }
        let items = query.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        if !items.isEmpty { c.queryItems = items }
        // Every part above is escaped by URLComponents, so an address always comes out.
        return c.url ?? URL(string: "\(Self.scheme)://new")!
    }
}

/// The action asked while no screen could take it: a cold launch from the Action button, a control or
/// a link. It waits here until the first screen is up, runs once, and is dropped when it is too old, so
/// a microphone never opens for a press the person has forgotten.
public struct PendingShortcutStore {
    /// Face ID, a cold launch and a slow first screen fit in this.
    public static let lifetime: TimeInterval = 90
    /// Posted when an action is stored, for a screen already up.
    public static let changed = Notification.Name("fondation.shortcuts.pending")
    static let key = "fondation.shortcuts.pending.v1"

    private let defaults: UserDefaults

    /// The app group when the binary has it: a control may run its intent outside the app.
    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? FondationWidgetStore.defaults ?? .standard
    }

    /// The newest ask replaces the one before.
    public func put(_ link: ShortcutLink, now: Date = .now) {
        defaults.set(["url": link.url.absoluteString, "at": now.timeIntervalSince1970] as [String: Any], forKey: Self.key)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    /// The waiting action, removed: the next call gives nil.
    public func take(now: Date = .now) -> ShortcutLink? {
        guard let entry = defaults.dictionary(forKey: Self.key) else { return nil }
        defaults.removeObject(forKey: Self.key)
        guard let at = entry["at"] as? Double, let raw = entry["url"] as? String, let url = URL(string: raw) else { return nil }
        let age = now.timeIntervalSince1970 - at
        guard age >= -5, age <= Self.lifetime else { return nil }
        return ShortcutLink(url: url)
    }
}
