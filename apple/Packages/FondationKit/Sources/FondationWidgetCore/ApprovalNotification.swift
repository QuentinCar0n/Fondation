import Foundation

// [IOS-3] [NOT-2] Approvals answered from an iPhone notification: the words, the rich preview
// payload read by the notification content extension, and the outbox of answers that wait for
// the Mac (weak network). Shared by the app and the extension, so it lives here with no UI.
// Words and scopes come from [CORE-1] (`ApprovalVerb`, `ApprovalScope`, `ApprovalWords`).

/// Keys of `userInfo` the content extension reads, and the context line it shows.
public enum ApprovalNotificationPayload {
    /// Command of a thread approval, shown in monospace.
    public static let commandKey = "approvalCommand"
    /// The title of a saved password card (#2), shown as text.
    public static let secretKey = "approvalSecret"
    /// Project name or bot name, left of the context line.
    public static let sourceKey = "approvalSource"
    /// Machine name ("MacBook Pro").
    public static let machineKey = "approvalMachine"
    /// Set on a bot card: the header shows the bot's initial instead of a folder.
    public static let botNameKey = "approvalBotName"
    /// File name of the bot screen capture in the app group (`previewDirectory`).
    public static let previewFileKey = "approvalPreviewFile"
    /// Target ring of the capture, "x,y,w,h" in fractions of the image.
    public static let previewTargetKey = "approvalPreviewTarget"
    /// Set when the body is the whole request: the notification offers Allow. Else it offers Open.
    public static let wholeKey = "approvalWhole"
    /// Marks a result notification (confirmation, queued, refused): passive, no actions.
    public static let resultKey = "approvalResult"

    public struct Content: Equatable, Sendable {
        public var command: String?
        public var secret: String?
        public var source: String?
        public var machine: String?
        public var botName: String?
        public var previewFile: String?
        public var previewTarget: [Double]?
    }

    public static func parse(_ info: [AnyHashable: Any]) -> Content {
        func s(_ k: String) -> String? {
            guard let v = info[k] as? String else { return nil }
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        return Content(command: s(commandKey), secret: s(secretKey), source: s(sourceKey), machine: s(machineKey), botName: s(botNameKey),
                       previewFile: s(previewFileKey), previewTarget: s(previewTargetKey).flatMap(decodeTarget))
    }

    public static func encodeTarget(_ t: [Double]) -> String? {
        guard t.count == 4, t.allSatisfy(\.isFinite) else { return nil }
        return t.map { String($0) }.joined(separator: ",")
    }

    public static func decodeTarget(_ s: String) -> [Double]? {
        let n = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return n.count == 4 && n.allSatisfy(\.isFinite) ? n : nil
    }

    /// "notes-app · MacBook Pro · 2 min ago". Empty parts are left out.
    public static func contextLine(source: String?, machine: String?, date: Date, now: Date = Date()) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        let age = now.timeIntervalSince(date) < 30 ? "now" : f.localizedString(for: date, relativeTo: now)
        return [source, machine, age].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Short words for what is being answered ("git push origin main"), one line, at most 48 characters.
    public static func summary(command: String?, fallback: String?) -> String {
        let raw = [command, fallback].compactMap { $0 }
            .map { $0.split(whereSeparator: \.isNewline).first.map(String.init) ?? "" }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        return raw.count > 48 ? String(raw.prefix(47)) + "…" : raw
    }

    /// Captures shared with the content extension (app group). nil without the group.
    public static func previewDirectory() -> URL? {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: FondationWidgetStore.appGroup) else { return nil }
        let dir = root.appendingPathComponent("ApprovalPreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// An answer sent from a notification and not yet confirmed by the daemon.
public struct PendingApprovalAnswer: Codable, Equatable, Sendable, Identifiable {
    /// Also the daemon idempotency key: the same answer sent twice is applied once.
    public var id: String
    public var threadId: String
    public var requestId: String
    public var choice: ApprovalScope
    public var isBot: Bool
    /// The notification that asked: results replace it (same identifier).
    public var notificationId: String
    public var noticeKey: String?
    public var summary: String
    public var machine: String
    public var createdAt: Date
    public var attempts: Int
    public var nextAttemptAt: Date

    public init(id: String = "k_\(UUID().uuidString)", threadId: String, requestId: String, choice: ApprovalScope,
                isBot: Bool, notificationId: String, noticeKey: String?, summary: String, machine: String, now: Date = Date()) {
        self.id = id
        self.threadId = threadId
        self.requestId = requestId
        self.choice = choice
        self.isBot = isBot
        self.notificationId = notificationId
        self.noticeKey = noticeKey
        self.summary = summary
        self.machine = machine
        self.createdAt = now
        self.attempts = 0
        self.nextAttemptAt = now
    }
}

/// What one try of a pending answer gave.
public enum ApprovalSendOutcome: Equatable, Sendable {
    /// The daemon took it (2xx), or the request already holds this same answer.
    case confirmed
    /// The request was answered otherwise (another device, the app): nothing to send.
    case alreadyAnswered
    /// The daemon said no (4xx): sending again would not help.
    case refused
    /// No answer, a timeout or a server error: tried again later.
    case retry

    /// Outcome of the dispatch HTTP status (nil: no response at all).
    public static func dispatch(status: Int?) -> ApprovalSendOutcome {
        guard let status else { return .retry }
        switch status {
        case 200..<300: return .confirmed
        case 408, 429: return .retry
        case 400..<500: return .refused
        default: return .retry
        }
    }

    /// The request is closed: our own answer landed if its decision matches the choice.
    public static func closed(decisionApproves: Bool?, choice: ApprovalScope) -> ApprovalSendOutcome {
        guard let d = decisionApproves else { return .alreadyAnswered }
        return d == choice.approves ? .confirmed : .alreadyAnswered
    }
}

/// Persistent queue of answers waiting for the Mac, with backoff.
public struct ApprovalAnswerQueue: Codable, Equatable, Sendable {
    public private(set) var items: [PendingApprovalAnswer] = []
    /// An approval older than this is not sent any more: the user is told to open the app.
    public static let maxAge: TimeInterval = 12 * 3600

    public init(items: [PendingApprovalAnswer] = []) { self.items = items }

    public var isEmpty: Bool { items.isEmpty }

    public subscript(id: String) -> PendingApprovalAnswer? { items.first { $0.id == id } }

    /// One answer per request: a newer tap on the same request replaces the older one.
    public mutating func add(_ a: PendingApprovalAnswer) {
        items.removeAll { $0.threadId == a.threadId && $0.requestId == a.requestId }
        items.append(a)
    }

    public mutating func remove(_ id: String) { items.removeAll { $0.id == id } }

    public func due(_ now: Date = Date()) -> [PendingApprovalAnswer] { items.filter { $0.nextAttemptAt <= now } }

    /// Earliest next try, nil when empty.
    public var nextAttemptAt: Date? { items.map(\.nextAttemptAt).min() }

    public mutating func markFailed(_ id: String, now: Date = Date()) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].attempts += 1
        items[i].nextAttemptAt = now.addingTimeInterval(Self.backoff(items[i].attempts))
    }

    /// Network came back or the app woke: every answer is due now.
    public mutating func makeAllDue(_ now: Date = Date()) {
        for i in items.indices { items[i].nextAttemptAt = min(items[i].nextAttemptAt, now) }
    }

    /// Removes and returns answers too old to send.
    public mutating func dropExpired(_ now: Date = Date()) -> [PendingApprovalAnswer] {
        let old = items.filter { now.timeIntervalSince($0.createdAt) > Self.maxAge }
        items.removeAll { now.timeIntervalSince($0.createdAt) > Self.maxAge }
        return old
    }

    /// 2, 5, 10, 20, 30, then 60 s.
    public static func backoff(_ attempts: Int) -> TimeInterval {
        let steps: [TimeInterval] = [2, 5, 10, 20, 30]
        return attempts >= 1 && attempts <= steps.count ? steps[attempts - 1] : 60
    }
}

/// Words of the notification that replaces the asking one once something is known.
public enum ApprovalResultText {
    public static func confirmed(_ a: PendingApprovalAnswer) -> (title: String, body: String) {
        (answer(a), "Sent to \(a.machine).")
    }

    public static func queued(_ a: PendingApprovalAnswer) -> (title: String, body: String) {
        (answer(a), "Answer will be sent when \(a.machine) is back.")
    }

    /// A yes to a locked password manager allows nothing: the Mac shows its unlock prompt.
    private static func answer(_ a: PendingApprovalAnswer) -> String {
        a.choice.approves && SecretApprovalID.isUnlock(a.requestId) ? join(ApprovalWords.unlockRequested, a.summary)
            : ApprovalWords.trace(a.choice, action: a.summary)
    }

    public static func alreadyAnswered(_ a: PendingApprovalAnswer) -> (title: String, body: String) {
        (join("Already answered", a.summary), "Nothing was sent.")
    }

    public static func refused(_ a: PendingApprovalAnswer) -> (title: String, body: String) {
        (join("Not sent", a.summary), "\(a.machine) did not take the answer. Open Fondation to answer.")
    }

    public static func expired(_ a: PendingApprovalAnswer) -> (title: String, body: String) {
        (join("Not sent", a.summary), "\(a.machine) stayed out of reach. Open Fondation to answer.")
    }

    private static func join(_ word: String, _ summary: String) -> String {
        summary.isEmpty ? word : "\(word) · \(summary)"
    }
}
