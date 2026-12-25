import Foundation
import FondationWidgetCore

// What Shortcuts and Siri can pick from (#3): the chats, projects, worktrees and agents of the Mac in
// use, read from the same `api/shell` as the app. The last copy stays on the device, so a shortcut that
// names a chat still finds it while the Mac is away, and the error then says so.

public struct ShortcutDirectory: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable, CaseIterable {
        case needsApproval, needsAnswer, working, failed, idle

        public var needsYou: Bool { self == .needsApproval || self == .needsAnswer }
    }

    public struct Chat: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var projectId: String
        public var projectName: String
        public var branch: String?
        public var worktreePath: String?
        public var pinned: Bool
        public var phase: Phase
        public var updatedAtMs: Int64
        public var runtimeMode: String

        /// A chat just started by its first message, before the Mac lists it.
        public static func started(id: String, text: String, projectId: String, projectName: String, runtimeMode: String) -> Chat {
            let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
            return Chat(id: id, title: String(line.prefix(60)), projectId: projectId, projectName: projectName, branch: nil, worktreePath: nil,
                        pinned: false, phase: .working, updatedAtMs: 0, runtimeMode: runtimeMode)
        }
    }

    public struct Item: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var detail: String?

        public init(id: String, name: String, detail: String? = nil) {
            self.id = id
            self.name = name
            self.detail = detail
        }
    }

    /// The daemon this was read from: a copy from another Mac is never offered.
    public var base: String
    public var macName: String
    public var projects: [Item]
    public var chats: [Chat]
    public var agents: [Item]
    /// Agent, model and permission mode of a new chat, per project.
    public var defaults: [String: ProjectDefaults]

    public struct ProjectDefaults: Codable, Equatable, Sendable {
        public var agentId: String
        public var modelId: String?
        public var runtimeMode: String
    }

    public init(base: URL, shell: ShellSnapshot, providers: [ProviderInstanceStatus] = []) {
        self.base = base.absoluteString
        macName = shell.environment.name
        projects = shell.projects.filter { !$0.isNoProject }.map { Item(id: $0.id, name: $0.name, detail: $0.rootPath) }
        defaults = Dictionary(shell.projects.map {
            ($0.id, ProjectDefaults(agentId: $0.defaultProviderInstanceId, modelId: $0.defaultModelId, runtimeMode: $0.defaultRuntimeMode))
        }, uniquingKeysWith: { a, _ in a })
        let names = Dictionary(shell.projects.map { ($0.id, $0.isNoProject ? "" : $0.name) }, uniquingKeysWith: { a, _ in a })
        chats = Self.ranked(shell.activeThreads.filter { $0.isSideChat != true && $0.archivedAtMs == nil }.map {
            Self.chat($0, projectName: names[$0.projectId] ?? "")
        })
        agents = providers.filter(\.available).map { Item(id: $0.instanceId, name: $0.label) }
    }

    static func chat(_ t: ThreadSummary, projectName: String) -> Chat {
        let title = t.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return Chat(id: t.id, title: title.isEmpty ? "Chat" : title, projectId: t.projectId, projectName: projectName,
                    branch: t.branch, worktreePath: t.worktreePath, pinned: t.pinned == true, phase: phase(t),
                    updatedAtMs: t.updatedAtMs, runtimeMode: t.runtimeMode)
    }

    static func phase(_ t: ThreadSummary) -> Phase {
        if t.pendingRequestKind == "user_input" || (t.runState.isAwaitingInput && t.pendingApprovals == 0) { return .needsAnswer }
        if t.pendingApprovals > 0 || t.pendingRequestKind != nil { return .needsApproval }
        if t.runState.isWorking { return .working }
        return t.runState.kind == "failed" ? .failed : .idle
    }

    /// Pinned first, then the latest activity: the order Shortcuts lists.
    static func ranked(_ chats: [Chat]) -> [Chat] {
        chats.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.updatedAtMs == $1.updatedAtMs ? $0.id < $1.id : $0.updatedAtMs > $1.updatedAtMs
        }
    }

    // MARK: Queries

    public enum Filter: String, Sendable, CaseIterable { case recent, pinned, working, needsYou }

    /// Chats of a project (nil: all) that pass the filter, ranked.
    public func chats(_ filter: Filter = .recent, projectId: String? = nil, limit: Int = .max) -> [Chat] {
        let kept = chats.filter { c in
            guard projectId == nil || c.projectId == projectId else { return false }
            switch filter {
            case .recent: return true
            case .pinned: return c.pinned
            case .working: return c.phase == .working
            case .needsYou: return c.phase.needsYou
            }
        }
        // "Recent" is the latest activity, pinned or not; the others keep pinned chats first.
        let ordered = filter == .recent ? kept.sorted { $0.updatedAtMs > $1.updatedAtMs } : kept
        return Array(ordered.prefix(max(0, limit)))
    }

    /// Every word of `text` is in the title, the project or the branch, whatever the case and accents.
    public func chats(matching text: String) -> [Chat] {
        chats.filter { Self.matches(text, [$0.title, $0.projectName, $0.branch ?? ""]) }
    }

    public func projects(matching text: String) -> [Item] { projects.filter { Self.matches(text, [$0.name]) } }

    /// The chats asked for, in the order asked; one that left the Mac is missing from the result.
    public func chats(ids: [String]) -> [Chat] {
        ids.compactMap { id in chats.first { $0.id == id } }
    }

    /// One entry per worktree folder, latest activity first. `name`: its branch, else its folder.
    public var worktrees: [Item] {
        var seen = Set<String>()
        return chats.sorted { $0.updatedAtMs > $1.updatedAtMs }.compactMap { c in
            guard let path = c.worktreePath, !path.isEmpty, seen.insert(path).inserted else { return nil }
            let folder = (path as NSString).lastPathComponent
            return Item(id: path, name: c.branch?.isEmpty == false ? c.branch! : folder, detail: c.projectName.isEmpty ? folder : c.projectName)
        }
    }

    /// The chat a worktree opens on.
    public func newestChat(inWorktree path: String) -> Chat? {
        chats.filter { $0.worktreePath == path }.max { $0.updatedAtMs < $1.updatedAtMs }
    }

    static func matches(_ text: String, _ fields: [String]) -> Bool {
        func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }
        let words = fold(text).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return false }
        let hay = fold(fields.joined(separator: "\n"))
        return words.allSatisfy { hay.contains($0) }
    }

    // MARK: What a shortcut already chose

    /// The chats a shortcut names. The saved copy answers at once; a chat it no longer lists (a settled one)
    /// is read by itself with `thread`. A deleted chat is missing from the result; a Mac that does not
    /// answer is an error, not a missing chat.
    @MainActor
    public static func chosenChats(_ ids: [String], saved: ShortcutDirectory?,
                                   thread: (String) async throws -> ThreadSummary) async throws -> [Chat] {
        var found: [Chat] = []
        for id in ids {
            if let chat = saved?.chats.first(where: { $0.id == id }) { found.append(chat); continue }
            do {
                let t = try await thread(id)
                found.append(chat(t, projectName: saved?.projects.first { $0.id == t.projectId }?.name ?? ""))
            } catch ShortcutFailure.chatGone { continue }
        }
        return found
    }

    /// The projects, worktrees or agents a shortcut names: from the saved copy when it holds them all, so the
    /// action opens without waiting for a Mac that sleeps, else from `load`.
    @MainActor
    public static func chosenItems(_ ids: [String], saved: [Item]?, load: () async throws -> [Item]) async throws -> [Item] {
        if let saved, Set(ids).isSubset(of: saved.map(\.id)) { return saved.filter { ids.contains($0.id) } }
        return try await load().filter { ids.contains($0.id) }
    }

    // MARK: Last copy on the device

    static let key = "fondation.shortcuts.directory.v1"

    public func save(_ d: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self), data != d.data(forKey: Self.key) else { return }
        d.set(data, forKey: Self.key)
    }

    public static func saved(for base: URL, _ d: UserDefaults = .standard) -> ShortcutDirectory? {
        guard let data = d.data(forKey: key), let dir = try? JSONDecoder().decode(ShortcutDirectory.self, from: data),
              dir.base == base.absoluteString else { return nil }
        return dir
    }
}

/// One open approval, named by its chat and its request id: an answer goes to this request and no other.
public struct ShortcutRequest: Equatable, Sendable, Identifiable {
    public let threadId: String
    public let requestId: String
    public let chatTitle: String
    /// "Run a command", "Edit 3 files"...
    public let headline: String
    /// The command or the file, as the agent wrote it.
    public let target: String?
    /// "Can't be undone", "Outside the project folder".
    public let risk: String?
    /// The whole request is in `headline` and `target`: it can be allowed after reading them.
    public var isWhole = true

    private static let separator: Character = "|"
    public var id: String { "\(threadId)\(Self.separator)\(requestId)" }

    public static func split(_ id: String) -> (threadId: String, requestId: String)? {
        guard let i = id.firstIndex(of: separator) else { return nil }
        let t = String(id[..<i]), r = String(id[id.index(after: i)...])
        return t.isEmpty || r.isEmpty ? nil : (t, r)
    }

    /// The approvals of a chat still without an answer, oldest first.
    public static func open(in items: [TurnItem], threadId: String, chatTitle: String) -> [ShortcutRequest] {
        items.filter { $0.kind.type == "approval_request" && $0.kind.decision == nil }.compactMap { item in
            guard let rid = item.kind.requestId, !rid.isEmpty else { return nil }
            if item.isSecretApproval {
                let shown = ThreadStatusLine.approvalExcerpt(item, room: .shortcut)
                return ShortcutRequest(threadId: threadId, requestId: rid, chatTitle: chatTitle, headline: SecretApprovalWords.headline(rid),
                                       target: shown?.text, risk: nil, isWhole: shown?.isWhole == true)
            }
            let s = ApprovalSummary.of(title: item.kind.title, command: item.kind.command, path: item.kind.path)
            let about = [item.kind.command ?? item.kind.path, s.request, s.givesNoDetail ? ApprovalSummary.noDetail : nil]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            let shown = ApprovalExcerpt(about, room: .shortcut)
            return ShortcutRequest(threadId: threadId, requestId: rid, chatTitle: chatTitle, headline: s.headline,
                                   target: about.isEmpty ? nil : shown.text, risk: s.risk?.label,
                                   isWhole: !s.givesNoDetail && (about.isEmpty || shown.isWhole))
        }
    }

    /// What the person reads before the answer goes: the whole request, risk last.
    public var spokenSummary: String {
        [target.map { "\(headline): \($0)" } ?? headline, risk].compactMap { $0 }.joined(separator: "\n")
    }
}

/// Why an action did not happen, in words Siri says and Shortcuts shows.
public enum ShortcutFailure: Error, Equatable, Sendable, CustomLocalizedStringResourceConvertible {
    case unreachable, signedOut, notPaired, removed
    /// The message waits on this device and goes out once, later.
    case savedForLater
    case refused(String)
    case requestClosed, answerUnconfirmed, notConfirmedByOwner
    case dictationOff, dictationBusy
    case emptyMessage, chatGone, noProject

    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .unreachable:
            #if os(macOS)
            "The background service is not running. Open the app, then try again."
            #else
            "Your Mac can't be reached. Check that it is awake, then try again."
            #endif
        case .signedOut: "You're signed out. Open the app and sign in."
        case .notPaired: "No Mac is paired yet. Open the app to pair one."
        case .removed: "Your Mac removed this device. Pair it again in the app."
        case .savedForLater: "Your Mac can't be reached. The message is saved and sends from the app once it's back."
        case .refused(let why): "Your Mac refused: \(why)"
        case .requestClosed: "This request was already answered."
        case .answerUnconfirmed: "The answer could not be confirmed. Check the request in its chat."
        case .notConfirmedByOwner: "Nothing was answered. Confirm it's you, then try again."
        case .dictationOff: "Dictation is off. Turn it on in Settings > Voice."
        case .dictationBusy: "The last dictation is still being transcribed. Try again in a moment."
        case .emptyMessage: "The message is empty. Add some text."
        case .chatGone: "This chat is no longer on your Mac. Pick another one."
        case .noProject: "This project is no longer on your Mac. Pick another one."
        }
    }

    /// Reading the Mac: nil when it answered. `status` nil: no answer at all.
    public static func of(status: Int?) -> ShortcutFailure? {
        switch status {
        case .some(200..<300): nil
        case .some(401): .removed
        case .some(403): .refused("this device may not do that.")
        case .some(404): .chatGone
        default: .unreachable
        }
    }

    /// Answering a request: nil when the answer is the one the request now holds.
    public static func of(_ outcome: ApprovalSendOutcome) -> ShortcutFailure? {
        switch outcome {
        case .confirmed: nil
        case .alreadyAnswered: .requestClosed
        case .refused: .refused("it did not take the answer.")
        case .retry: .answerUnconfirmed
        }
    }
}
