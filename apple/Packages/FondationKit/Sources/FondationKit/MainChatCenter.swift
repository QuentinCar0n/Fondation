import Foundation
import Observation

// What the apps know of the main chat (#28): is it on, the live view of every other chat, and the
// open requests its cards answer. Everything is read again on the daemon's events, never on a timer.

@MainActor
@Observable
public final class MainChatCenter {
    public static let shared = MainChatCenter()

    /// Nil until the daemon answers, and for a daemon that has no main chat.
    public private(set) var status: MainChatStatus?
    /// The daemon has no main chat (404): nothing about it shows.
    public private(set) var isMissing = false
    public private(set) var overview: MainChatOverview?
    /// The open requests of the other chats, by request id.
    private(set) var requests: [String: ChildRequestEntry] = [:]
    /// Plans, links and other requests `child-requests` leaves out, by request id.
    private(set) var items: [String: TurnItem] = [:]
    public private(set) var isOpening = false
    /// Why the last `open` or `close` did not go through, in the daemon's words.
    public var failure: String?

    /// Opens a chat on this device's screen. Set by each app.
    @ObservationIgnored public var openChat: (String) -> Void = { _ in }

    @ObservationIgnored private weak var store: FondationStoreViewModel?
    @ObservationIgnored private var environmentId: String?
    @ObservationIgnored private var etag: String?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var lastRead: ContinuousClock.Instant?
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var misses = 0
    @ObservationIgnored private let defaults: UserDefaults

    /// Several chats working at once send many events: one read per second at most.
    static let interval: Duration = .seconds(1)
    /// A read that fails is asked again, a few times: while every chat is quiet, no event would.
    static let retry: (after: Duration, times: Int) = (.seconds(2), 3)

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    // MARK: State

    public var isOn: Bool { status?.offer == .on }

    /// What the top of a chat list shows.
    public enum Entry: Equatable {
        case none
        /// Never opened: a row that opens it.
        case offer(name: String)
        case chat(name: String, thread: ThreadSummary?)
    }

    public func entry(_ threads: [ThreadSummary]) -> Entry {
        let thread = threads.first(where: MainChat.isMain)
        guard let status else {
            // Not answered yet: a main chat already in the list keeps its place.
            if !isMissing, let thread { return .chat(name: thread.title, thread: thread) }
            return .none
        }
        switch status.offer {
        case .open: return .offer(name: status.name)
        case .on: return .chat(name: thread?.title ?? status.name, thread: thread)
        case .off: return .none
        }
    }

    /// The main chat while it is on: the lists give it its own row, and the daemon refuses to
    /// archive, delete, settle, snooze or move it.
    public func owns(_ thread: ThreadSummary) -> Bool {
        guard MainChat.isMain(thread) else { return false }
        return status.map { $0.offer == .on } ?? !isMissing
    }

    // MARK: Reading

    /// Follows this store's daemon. The other stores (guests, previews) change nothing here.
    public func start(_ store: FondationStoreViewModel) {
        self.store = store
        follow(store)
        if store.isConnected { readSoon(status: true) }
    }

    /// The store goes to another daemon, which may never answer: its saved list is all that shows.
    func environmentChanged(_ store: FondationStoreViewModel) {
        guard store === self.store else { return }
        forget()
        follow(store)
    }

    private func forget() {
        environmentId = nil
        status = nil
        overview = nil
        etag = nil
        requests = [:]
        items = [:]
        asked = []
        misses = 0
        isMissing = false
        failure = nil
    }

    /// Another daemon: what was known of the last one is not shown for this one.
    private func follow(_ store: FondationStoreViewModel) {
        guard let id = store.shell?.environment.environmentId, id != environmentId else { return }
        forget()
        environmentId = id
        status = defaults.data(forKey: Self.key(id)).flatMap { try? JSONDecoder().decode(MainChatStatus.self, from: $0) }
    }

    private static func key(_ environmentId: String) -> String { "fondation.mainChat.\(environmentId)" }

    /// A frame of the live stream, already applied to `store`.
    func received(_ frame: DecodedWireFrame, from store: FondationStoreViewModel) {
        guard store === self.store else { return }
        if frame.type == "shell" {
            follow(store)
            readSoon(status: true)
            return
        }
        guard frame.type == "event_delta", let type = frame.eventType else { return }
        switch type {
        case "thread_upserted", "thread_deleted":
            // The main chat came or went, maybe on another device.
            let main = Self.isMainChat(frame.event) && (!isOn || type == "thread_deleted")
            if isOn || main { readSoon(status: main) }
        case "main_chat.changed":
            readSoon(status: true)
        case "turn_item_upserted":
            if isOn, Self.isRequest(frame.event) { readSoon() }
        case "main_chat.open":
            if let id = Self.chatToOpen(frame.event, deviceId: NoticePresenceSync.shared.deviceId) { openChat(id) }
        default:
            break
        }
    }

    /// A thread event about the main chat: the row itself, or the id alone once it is deleted.
    nonisolated static func isMainChat(_ event: [String: Any]?) -> Bool {
        (event?["id"] ?? event?["thread_id"]) as? String == MainChat.threadId
    }

    nonisolated static func isRequest(_ event: [String: Any]?) -> Bool {
        guard let type = (event?["kind"] as? [String: Any])?["type"] as? String else { return false }
        return type.hasSuffix("_request") || type == "proposed_plan"
    }

    /// The chat `main_chat.open` opens here: only on the device it names.
    nonisolated static func chatToOpen(_ event: [String: Any]?, deviceId: String) -> String? {
        guard let device = event?["device_id"] as? String, device == deviceId else { return nil }
        return event?["thread_id"] as? String
    }

    private var statusAsked = false

    private func readSoon(status: Bool = false) {
        if status { statusAsked = true }
        guard pending == nil else { return }
        let clock = ContinuousClock()
        let wait = lastRead.map { max(.milliseconds(150), Self.interval - (clock.now - $0)) } ?? .zero
        pending = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.lastRead = clock.now
            if self.statusAsked {
                self.statusAsked = false
                await self.readStatus()
            }
            await self.readOverview()
        }
    }

    private func get(_ path: String, etag: String? = nil) async -> (status: Int, body: Data, etag: String?)? {
        guard let store else { return nil }
        let base = store.baseURL
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.timeoutInterval = 15
        // The tag is ours to compare: the system's cache would answer 200 in place of 304.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        guard let (body, response) = try? await store.daemonData(for: request),
              let http = response as? HTTPURLResponse, store.baseURL == base else { return nil }
        return (http.statusCode, body, http.value(forHTTPHeaderField: "ETag"))
    }

    private func readStatus() async {
        guard let answer = await get("api/main-chat") else { return }
        if answer.status == 404 {
            isMissing = true
            keep(nil)
        } else if answer.status == 200, let status = try? JSONDecoder().decode(MainChatStatus.self, from: answer.body) {
            isMissing = false
            keep(status)
        }
    }

    func keep(_ new: MainChatStatus?) {
        if status != new { status = new }
        if !isOn {
            overview = nil
            etag = nil
            requests = [:]
        }
        guard let environmentId else { return }
        defaults.set(new.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key(environmentId))
    }

    private func readOverview() async {
        guard isOn else { return }
        guard let answer = await get("api/main-chat/overview", etag: overview == nil ? nil : etag) else { return again() }
        guard answer.status == 200, isOn,
              let new = try? JSONDecoder().decode(MainChatOverview.self, from: answer.body) else { return }
        if overview != new { overview = new }
        // The tag is kept once the requests are here too: with it, the next read would skip them.
        etag = nil
        guard await readRequests() else { return again() }
        etag = answer.etag
        misses = 0
    }

    private func again() {
        guard misses < Self.retry.times else { return }
        misses += 1
        Task { [weak self] in
            try? await Task.sleep(for: Self.retry.after)
            self?.readSoon()
        }
    }

    /// The requests that wait, oldest first: the card above the composer shows them one at a time.
    var asks: [MainChatAsk] { MainChatAsk.all(overview, requests: Array(requests.values), items: items) }

    /// The real items behind the open requests: their cards need all their fields. False: some are
    /// not here yet.
    private func readRequests() async -> Bool {
        var complete = await readChildRequests()
        for chat in overview?.chats ?? [] {
            for decision in chat.waitsFor where await !find(decision, in: chat.threadId) { complete = false }
        }
        return complete
    }

    private func readChildRequests() async -> Bool {
        guard overview?.chats.contains(where: { !$0.waitsFor.isEmpty }) == true else {
            if !requests.isEmpty { requests = [:] }
            return true
        }
        guard let answer = await get("api/threads/\(MainChat.threadId)/child-requests"), answer.status == 200,
              let list = try? JSONDecoder().decode([ChildRequestEntry].self, from: answer.body) else { return false }
        let new = Dictionary(list.compactMap { e in e.item.kind.requestId.map { ($0, e) } }, uniquingKeysWith: { a, _ in a })
        if requests != new { requests = new }
        return true
    }

    /// Looks for the item of a decision in its own chat: a plan, a link, a move are not in `requests`.
    /// Any other request missing there is answered already. False: the chat could not be read.
    private func find(_ decision: ChatDecisionDTO, in threadId: String) async -> Bool {
        let id = decision.requestId
        guard ["plan", "link", "handoff"].contains(decision.kind), items[id] == nil, asked.insert(id).inserted else { return true }
        defer { asked.remove(id) }
        guard let answer = await get("api/threads/\(threadId)"), answer.status == 200,
              let page = try? JSONDecoder().decode(TimelinePage.self, from: answer.body) else { return false }
        if let found = page.items.last(where: { $0.id == id || $0.kind.requestId == id }) { items[id] = found }
        return true
    }

    // MARK: Actions

    /// Opens the main chat: creates it the first time, turns it on, then shows it.
    public func open() async {
        guard !isOpening else { return }
        isOpening = true
        defer { isOpening = false }
        guard await post("open", failed: "The main chat did not open.") else { return }
        await store?.refreshShell()
        if isOn { openChat(MainChat.threadId) }
        readSoon()
    }

    /// Settings: on or off, without leaving the page.
    public func turn(on: Bool) async {
        guard !isOpening else { return }
        isOpening = true
        defer { isOpening = false }
        guard await post(on ? "open" : "close", failed: on ? "The main chat did not turn on." : "The main chat did not turn off.") else { return }
        await store?.refreshShell()
        if on { readSoon() }
    }

    private func post(_ verb: String, failed words: String) async -> Bool {
        guard let store else { return false }
        failure = nil
        let base = store.baseURL
        var request = URLRequest(url: base.appendingPathComponent("api/main-chat/\(verb)"))
        request.httpMethod = "POST"
        let answer = try? await store.daemonData(for: request)
        guard store.baseURL == base else { return false } // the answer of a daemon that was left
        guard let (body, response) = answer else {
            failure = words
            return false
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let status = try? JSONDecoder().decode(MainChatStatus.self, from: body) else {
            // 409 comes with a sentence made to be shown.
            let said = code == 409 ? String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            failure = said.flatMap { $0.isEmpty ? nil : $0 } ?? words
            return false
        }
        keep(status)
        return true
    }
}
