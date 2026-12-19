import Foundation
import Observation

// Proactive routes of the bots (docs/bots/SPEC.md section 13.6):
//
//   GET  /api/bots/{id}/proactive                         settings
//   PUT  /api/bots/{id}/proactive                         200 settings; 400 out of bounds
//   GET  /api/bots/{id}/today                             Today feed
//   POST /api/bots/{id}/loops                             201 loop
//   POST /api/bots/{id}/loops/{loop}/{done|snooze|reopen|delete}
//   POST /api/bots/{id}/memory/suggestions/{sid}/accept   200 {etag}; 409 MEMORY.md changed
//   POST /api/bots/{id}/memory/suggestions/{sid}/dismiss  204
//   GET  /api/bots/{id}/memory/user, PUT                  USER.md (ETag / If-Match)
//
// The settings write, USER.md and an accepted suggestion need the daemon's API token like
// `PUT /memory` (`daemonData` sends it, one retry after a 401).

/// Session the proactive requests go through instead of the store's (tests).
enum BotProactiveTransport {
    @TaskLocal static var session: URLSession?
}

public enum BotLoopAction: Equatable, Sendable {
    case done
    case snooze(untilMs: Int64?)
    case reopen
    case delete

    var path: String {
        switch self {
        case .done: "done"
        case .snooze: "snooze"
        case .reopen: "reopen"
        case .delete: "delete"
        }
    }

    var body: Data? {
        if case .snooze(let until?) = self { return try? JSONSerialization.data(withJSONObject: ["until": until]) }
        return nil
    }
}

@MainActor
public extension FondationStoreViewModel {
    func botProactiveSettings(_ id: String) async -> BotProactiveSettings? {
        let (code, data, _) = await proactiveRequest("api/bots/\(id)/proactive")
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotProactiveSettings.self, from: data)
    }

    func saveBotProactiveSettings(_ id: String, _ settings: BotProactiveSettings) async -> Result<BotProactiveSettings, BotsAPIError> {
        guard let body = try? JSONEncoder().encode(settings) else {
            return .failure(BotsAPIError(status: 0, message: "Could not encode the settings", code: nil))
        }
        let (code, data, _) = await proactiveRequest("api/bots/\(id)/proactive", method: "PUT", body: body)
        guard (200..<300).contains(code) else { return .failure(Self.botsAPIError(code, data)) }
        return .success((try? JSONDecoder().decode(BotProactiveSettings.self, from: data)) ?? settings)
    }

    /// Can the bots read Mail, the calendars and reminders on this Mac (SPEC 13.9).
    func botLocalDataStatus() async -> BotLocalDataStatus? {
        let (code, data, _) = await proactiveRequest("api/bots/local-data/status")
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotLocalDataStatus.self, from: data)
    }

    /// Shows the Calendars and Reminders prompts on the Mac (once each), then the status.
    func requestBotLocalDataAccess() async -> BotLocalDataStatus? {
        let (code, data, _) = await proactiveRequest("api/bots/local-data/request-access", method: "POST")
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotLocalDataStatus.self, from: data)
    }

    func botToday(_ id: String) async -> BotTodayFeed? {
        let (code, data, _) = await proactiveRequest("api/bots/\(id)/today")
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotTodayFeed.self, from: data)
    }

    /// nil on success, else the daemon's message.
    func botLoopAction(_ id: String, loopId: String, _ action: BotLoopAction) async -> String? {
        let (code, data, _) = await proactiveRequest("api/bots/\(id)/loops/\(loopId)/\(action.path)", method: "POST", body: action.body)
        return (200..<300).contains(code) ? nil : Self.botsErrorMessage(code, data)
    }

    func addBotLoop(_ id: String, title: String, dueAt: Int64? = nil) async -> BotLoop? {
        var obj: [String: Any] = ["title": title]
        if let dueAt { obj["dueAt"] = dueAt }
        let body = try? JSONSerialization.data(withJSONObject: obj)
        let (code, data, _) = await proactiveRequest("api/bots/\(id)/loops", method: "POST", body: body)
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotLoop.self, from: data)
    }

    /// Appends the suggestion to MEMORY.md (only while it is still at `ifMatch` when given).
    func acceptMemorySuggestion(_ id: String, suggestionId: String, ifMatch: String? = nil) async -> BotMemorySaveResult {
        var extra: [String: String] = [:]
        if let ifMatch { extra["If-Match"] = ifMatch }
        let (code, data, headers) = await proactiveRequest("api/bots/\(id)/memory/suggestions/\(suggestionId)/accept",
                                                           method: "POST", headers: extra)
        if (200..<300).contains(code) {
            let tag = Self.etag(headers) ?? ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["etag"] as? String
            return .saved(etag: tag)
        }
        if code == 409 || code == 412 { return .conflict }
        return .failed(Self.botsErrorMessage(code, data))
    }

    func dismissMemorySuggestion(_ id: String, suggestionId: String) async -> Bool {
        let (code, _, _) = await proactiveRequest("api/bots/\(id)/memory/suggestions/\(suggestionId)/dismiss", method: "POST")
        return (200..<300).contains(code)
    }

    /// `USER.md` and its version; nil when it could not be read.
    func botUserFile(_ id: String) async -> BotMemoryFile? {
        let (code, data, headers) = await proactiveRequest("api/bots/\(id)/memory/user")
        guard (200..<300).contains(code) else { return nil }
        return BotMemoryFile(text: String(decoding: data, as: UTF8.self), etag: Self.etag(headers))
    }

    func saveBotUserFile(_ id: String, _ text: String, ifMatch: String?) async -> BotMemorySaveResult {
        var extra: [String: String] = [:]
        if let ifMatch { extra["If-Match"] = ifMatch }
        let (code, data, headers) = await proactiveRequest("api/bots/\(id)/memory/user", method: "PUT", body: Data(text.utf8),
                                                           contentType: "text/markdown; charset=utf-8", headers: extra)
        return Self.memorySaveResult(code: code, data: data, headers: headers)
    }

    private func proactiveRequest(_ path: String, method: String = "GET", body: Data? = nil,
                                  contentType: String = "application/json",
                                  headers extra: [String: String] = [:]) async -> (Int, Data, [String: String]) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (k, v) in extra { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (data, resp) = try? await daemonData(for: req, via: BotProactiveTransport.session),
              let http = resp as? HTTPURLResponse else { return (0, Data(), [:]) }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let k = k as? String, let v = v as? String { headers[k] = v }
        }
        if let tag = http.value(forHTTPHeaderField: "ETag") { headers["ETag"] = tag }
        return (http.statusCode, data, headers)
    }
}

/// Today feeds of the bots, shared by the sidebar badges, the bot pages and the notifier.
@MainActor
@Observable
public final class BotProactiveStore {
    public static let shared = BotProactiveStore()

    public private(set) var feeds: [String: BotTodayFeed] = [:]
    /// Items acted on and waiting for the daemon: hidden at once so the card collapses.
    public private(set) var hidden: Set<String> = []
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// Per bot, what the last notice decision accounted for (`BotProactiveNotice.Base`).
    @ObservationIgnored private var noticeBases: [String: BotProactiveNotice.Base] = [:]

    public init() {}

    public func feed(_ botId: String) -> BotTodayFeed? { feeds[botId] }

    public func isProactive(_ botId: String) -> Bool { feeds[botId]?.proactive.enabled ?? false }

    /// "Needs you" items not hidden by a pending action.
    public func needsYou(_ botId: String) -> [BotNeedsYouItem] {
        (feeds[botId]?.needsYou ?? []).filter { !hidden.contains($0.id) }
    }

    public func needsYouCount(_ botId: String) -> Int { needsYou(botId).count }

    /// Fetches the feed of one bot; returns it (nil when the daemon did not answer).
    @discardableResult
    public func refresh(_ botId: String, store: FondationStoreViewModel) async -> BotTodayFeed? {
        guard !inFlight.contains(botId) else { return feeds[botId] }
        inFlight.insert(botId)
        defer { inFlight.remove(botId) }
        guard let f = await store.botToday(botId) else { return nil }
        if feeds[botId] != f { feeds[botId] = f }
        if noticeBases[botId] == nil { noticeBases[botId] = .init(feed: f) }
        hidden = hidden.filter { id in f.needsYou.contains { $0.id == id } }
        return f
    }

    public func refreshAll(store: FondationStoreViewModel) async {
        let ids = store.bots.map(\.id)
        feeds = feeds.filter { ids.contains($0.key) }
        // One after the other: the daemon is local and each answer is small.
        for id in ids { _ = await refresh(id, store: store) }
    }

    /// Refreshes every bot now and then every `seconds` while the app runs.
    public func startPolling(store: FondationStoreViewModel, every seconds: Double = 60) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self, weak store] in
            while !Task.isCancelled {
                guard let self, let store else { return }
                // Not connected yet (app launch): look again soon, so cards fill as soon as the
                // daemon answers instead of showing an empty day for a whole period.
                guard store.isConnected else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                await self.refreshAll(store: store)
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    public func setFeed(_ feed: BotTodayFeed) { feeds[feed.botId] = feed }

    /// Acts on a "Needs you" item: hides it at once (the card collapses), runs `action`, then
    /// refreshes the feed. A failed action shows the card again; returns whether it succeeded.
    @discardableResult
    public func act(on itemId: String, botId: String, store: FondationStoreViewModel,
                    _ action: () async -> Bool) async -> Bool {
        hidden.insert(itemId)
        let ok = await action()
        if !ok { hidden.remove(itemId) }
        _ = await refresh(botId, store: store)
        return ok
    }

    public func hide(_ itemId: String) { hidden.insert(itemId) }
    public func unhide(_ itemId: String) { hidden.remove(itemId) }

    /// The notice of a finished turn in a proactive bot's home thread (SPEC 13.2): nil for a
    /// quiet check, "✦ <bot>" with the bot's own words for a proactive message or a briefing, the
    /// draft as it is otherwise.
    public func shape(_ draft: NoticeDraft, bots: [Bot], store: FondationStoreViewModel,
                      delay: Duration = .milliseconds(1500)) async -> NoticeDraft? {
        guard draft.category == .turnFinished, let threadId = draft.threadId,
              let bot = bots.first(where: { $0.homeThreadId == threadId }) else { return draft }
        switch await noticeForFinishedTurn(botId: bot.id, store: store, delay: delay) {
        case .quiet:
            return nil
        case .message(let title, let body):
            var d = draft
            d.title = title == "Proactive" ? "✦ \(BotFace.titled(bot))" : "✦ \(BotFace.titled(bot)) · \(title)"
            d.body = String(body.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "✦ ", with: "").prefix(240))
            return d
        case .ordinary:
            return draft
        }
    }

    /// What a finished home-thread turn means: waits briefly for the daemon's reply hook, then
    /// compares the feed with the one before (SPEC 13.2). `.ordinary` for a bot that is not
    /// proactive.
    public func noticeForFinishedTurn(botId: String, store: FondationStoreViewModel,
                                      delay: Duration = .milliseconds(1500)) async -> BotProactiveNotice {
        guard let known = feeds[botId], known.proactive.enabled else { return .ordinary }
        let base = noticeBases[botId] ?? .init(feed: known)
        try? await Task.sleep(for: delay)
        guard let after = await refresh(botId, store: store) else { return .ordinary }
        noticeBases[botId] = .init(feed: after)
        return BotProactiveNotice.decide(base: base, after: after)
    }
}
