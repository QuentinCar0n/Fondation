import CryptoKit
import Foundation

// `/api/bots` routes (docs/bots/SPEC.md section 7) and the live bot events (`bot.updated`,
// `bot.journal`, `bots.stopped`, `bots.screen`). Those events are pushed with sequence 0 and
// never stored in the event log: the list is fetched again on every `shell` frame so a client
// that missed some while disconnected catches up.

/// Decodes the elements of a JSON array one by one: an element that does not decode is skipped.
private struct LossyList<Element: Decodable>: Decodable {
    let items: [Element]

    private struct Slot: Decodable {
        let value: Element?
        init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        items = try [Slot](from: decoder).compactMap(\.value)
    }
}

/// `GET /api/bots/state`: global stop and the bot driving the screen.
struct BotsStateDTO: Decodable {
    let stopped: Bool?
    let screenHolder: String?
}

/// `MEMORY.md` of a bot with its version (`ETag` of `GET /api/bots/{id}/memory`).
public struct BotMemoryFile: Equatable, Sendable {
    public let text: String
    /// Sent back as `If-Match` on save; nil from a daemon that does not version the file.
    public let etag: String?

    public init(text: String, etag: String?) {
        self.text = text
        self.etag = etag
    }

    /// The daemon's `ETag` for this content: the quoted sha256 hex of its UTF-8 bytes. Used after
    /// a save, whose `204` carries no tag.
    public static func etag(for text: String) -> String {
        let hex = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\"\(hex)\""
    }
}

/// Result of `PUT /api/bots/{id}/memory`.
public enum BotMemorySaveResult: Equatable, Sendable {
    /// Saved; the new version when the daemon sent one.
    case saved(etag: String?)
    /// The file changed since it was read (`If-Match` mismatch: 409, or 412).
    case conflict
    case failed(String)
}

/// True for a card preview route (`/api/bots/{id}/cards/{request}/preview`): the only daemon
/// path a `preview_path` may load.
public func isBotPreviewPath(_ path: String) -> Bool {
    let parts = path.drop { $0 == "/" }.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 6, parts[0] == "api", parts[1] == "bots", parts[3] == "cards", parts[5] == "preview" else { return false }
    let safe = { (s: Substring) in !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") } }
    return safe(parts[2]) && safe(parts[4])
}

@MainActor
public extension FondationStoreViewModel {
    // MARK: URLs

    /// Image URL of a card preview: `preview_path` is a daemon path (`/api/bots/{id}/cards/{request}/preview`,
    /// checked with `isBotPreviewPath` before loading).
    func botPreviewURL(_ path: String) -> URL {
        baseURL.appendingPathComponent(String(path.drop { $0 == "/" }))
    }

    /// Thumbnail of a journal entry (`hasThumb`).
    func botThumbURL(_ entryId: String) -> URL {
        baseURL.appendingPathComponent("api/bots/journal/\(entryId)/thumb")
    }

    // MARK: List

    /// `GET /api/bots`; nil when the request failed, empty when the daemon has no bots route.
    /// Updates `bots` unless a newer request or an environment switch came meanwhile.
    @discardableResult
    func loadBots() async -> [Bot]? {
        let generation = nextBotsGeneration()
        let (code, data) = await botsRequest("api/bots")
        guard let list = Self.botsList(code: code, data: data) else { return nil }
        applyBotsList(list, generation: generation)
        return list
    }

    /// Bot list, global stop and screen holder (`GET /api/bots/state`; KV `bots.stopped` on a
    /// daemon older than that route).
    func refreshBots() async {
        _ = await refreshBotsReporting()
    }

    /// Like `refreshBots`, and says whether the bot list could be read: false when the Mac did not
    /// answer, so a screen does not take "no answer" for "no bots".
    func refreshBotsReporting() async -> Bool {
        let base = baseURL
        async let list = loadBots()
        async let state = botsRequest("api/bots/state")
        let loadedList = await list != nil
        let (code, data) = await state
        guard baseURL == base else { return loadedList }
        if !applyBotsState(code: code, data: data) {
            let (kvCode, kvData) = await fetchKVStatus("bots.stopped")
            guard baseURL == base else { return loadedList }
            applyStoppedKV(code: kvCode, data: kvData)
        }
        return loadedList
    }

    /// Decoded `GET /api/bots` answer: 404 (no bots runtime) is an empty list, other failures nil.
    nonisolated static func botsList(code: Int, data: Data) -> [Bot]? {
        if code == 404 { return [] }
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(LossyList<Bot>.self, from: data).items
    }

    func nextBotsGeneration() -> Int {
        botsGeneration += 1
        return botsGeneration
    }

    /// Applies a list fetched by request `generation`; false (ignored) when a newer one started.
    @discardableResult
    func applyBotsList(_ list: [Bot], generation: Int) -> Bool {
        guard generation == botsGeneration else { return false }
        // Same list: no write, so views that read `bots` (chats list, bot page) do not render again.
        if bots != list { bots = list }
        if let first = list.first { botScreenHolder = first.screenHolder }
        return true
    }

    /// `GET /api/bots/state` answer. False only on 404 (older daemon): the caller falls back to the KV.
    @discardableResult
    func applyBotsState(code: Int, data: Data) -> Bool {
        if code == 404 { return false }
        guard (200..<300).contains(code),
              let state = try? JSONDecoder().decode(BotsStateDTO.self, from: data) else { return true }
        if let stopped = state.stopped { botsStopped = stopped }
        setScreenHolder(state.screenHolder)
        return true
    }

    /// KV `bots.stopped`: absent (404) means not stopped; a failed read changes nothing.
    func applyStoppedKV(code: Int, data: Data) {
        if code == 404 {
            botsStopped = false
        } else if (200..<300).contains(code),
                  let flag = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? Bool {
            botsStopped = flag
        }
    }

    /// Forgets the bots of the daemon that was left (`reconnect(to:)`).
    func resetBotsState() {
        botsRefreshTask?.cancel()
        botsRefreshTask = nil
        botsGeneration += 1
        bots = []
        botsStopped = false
        botScreenHolder = nil
        botLatestJournal = [:]
    }

    private func setScreenHolder(_ holder: String?) {
        botScreenHolder = holder
        for i in bots.indices where bots[i].screenHolder != holder { bots[i].screenHolder = holder }
    }

    /// `GET /api/bots/{id}`: the bot with its waiting inbox entries and the turn in progress.
    func botDetail(_ id: String) async -> BotDetail? {
        let (code, data) = await botsRequest("api/bots/\(id)")
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotDetail.self, from: data)
    }

    // MARK: Create, edit, delete

    func createBot(name: String, avatar: String, template: BotTemplate, engine: BotEngineDTO,
                   persona: String? = nil, mode: BotMode? = nil) async -> Result<Bot, BotsAPIError> {
        let request = BotCreateRequest(name: name, avatar: avatar, template: template, engine: engine, persona: persona, mode: mode)
        let body = try? JSONEncoder().encode(request)
        let (code, data) = await botsRequest("api/bots", method: "POST", body: body)
        guard (200..<300).contains(code) else {
            return .failure(Self.botsAPIError(code, data))
        }
        guard let bot = try? JSONDecoder().decode(Bot.self, from: data) else {
            return .failure(BotsAPIError(status: code, message: "Unexpected answer from the daemon"))
        }
        if !bots.contains(where: { $0.id == bot.id }) { bots.append(bot) }
        requestBotsRefresh()
        return .success(bot)
    }

    /// `PATCH /api/bots/{id}` with camelCase fields (`name`, `mode`, `policy`...). nil on
    /// success, else the daemon's message.
    func updateBot(_ id: String, patch: [String: Any]) async -> String? {
        await updateBotError(id, patch: patch)?.message
    }

    /// `updateBot` with the daemon's refusal whole (status, message and `code`), so a native
    /// engine refusal can be shown under its field. nil when saved.
    func updateBotError(_ id: String, patch: [String: Any]) async -> BotsAPIError? {
        await updateBotError(id, patch: patch, via: nil)
    }

    internal func updateBotError(_ id: String, patch: [String: Any], via session: URLSession?) async -> BotsAPIError? {
        // `data(withJSONObject:)` raises (not throws) on a value JSON cannot hold.
        guard JSONSerialization.isValidJSONObject(patch) else { return BotsAPIError(status: 400, message: "Invalid change") }
        let body = try? JSONSerialization.data(withJSONObject: patch)
        let (code, data) = await botsRequest("api/bots/\(id)", method: "PATCH", body: body, via: session)
        guard (200..<300).contains(code) else { return Self.botsAPIError(code, data) }
        if var bot = try? JSONDecoder().decode(Bot.self, from: data),
           let i = bots.firstIndex(where: { $0.id == id }) {
            bot.pending = bot.pending ?? bots[i].pending
            bot.screenHolder = bots[i].screenHolder
            bots[i] = bot
        }
        return nil
    }

    func deleteBot(_ id: String) async -> String? {
        let (code, data) = await botsRequest("api/bots/\(id)", method: "DELETE")
        guard Self.botDeleteSucceeded(code) else { return Self.botsErrorMessage(code, data) }
        forgetBot(id)
        return nil
    }

    private func forgetBot(_ id: String) {
        bots.removeAll { $0.id == id }
        botLatestJournal[id] = nil
        if botScreenHolder == id { setScreenHolder(nil) }
    }

    // MARK: Pause, resume, global stop

    func pauseBot(_ id: String) async -> String? {
        let (code, data) = await botsRequest("api/bots/\(id)/pause", method: "POST")
        return (200..<300).contains(code) ? nil : Self.botsErrorMessage(code, data)
    }

    func resumeBot(_ id: String) async -> String? {
        let (code, data) = await botsRequest("api/bots/\(id)/resume", method: "POST")
        return (200..<300).contains(code) ? nil : Self.botsErrorMessage(code, data)
    }

    /// True when the daemon accepted the stop (not inferred from `botsStopped`, which may
    /// already be true).
    @discardableResult
    func stopAllBots() async -> Bool {
        let (code, _) = await botsRequest("api/bots/stop-all", method: "POST")
        let ok = (200..<300).contains(code)
        if ok { botsStopped = true }
        await refreshBots()
        return ok
    }

    func resumeAllBots() async {
        let (code, _) = await botsRequest("api/bots/resume-all", method: "POST")
        if (200..<300).contains(code) { botsStopped = false }
        await refreshBots()
    }

    // MARK: Journal, screen, memory, schedules

    /// Newest first. `before` is an exclusive `createdAt` cursor; `inboxId` keeps one turn.
    func botJournal(_ id: String, before: Int64? = nil, limit: Int = 50, inboxId: String? = nil) async -> [BotJournalEntry] {
        await botJournalPage(id, before: before, limit: limit, inboxId: inboxId) ?? []
    }

    /// Like `botJournal`, nil when the Mac did not answer (an empty page is a real empty journal).
    func botJournalPage(_ id: String, before: Int64? = nil, limit: Int = 50, inboxId: String? = nil) async -> [BotJournalEntry]? {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "before", value: String(before))) }
        if let inboxId { query.append(URLQueryItem(name: "inbox", value: inboxId)) }
        let (code, data) = await botsRequest("api/bots/\(id)/journal", query: query)
        guard (200..<300).contains(code) else { return nil }
        return (try? JSONDecoder().decode(LossyList<BotJournalEntry>.self, from: data).items) ?? []
    }

    /// Latest capture of the bot's screen, held up to `waitMs` until it differs from `since`
    /// (an ETag from an earlier call). Image and its tag, or nil when nothing changed or the
    /// request failed.
    func botScreen(_ id: String, since: String? = nil, waitMs: Int = 1500) async -> (Data, String)? {
        var query = [URLQueryItem(name: "waitMs", value: String(waitMs))]
        if let since { query.append(URLQueryItem(name: "since", value: since)) }
        let timeout = TimeInterval(waitMs) / 1000 + 15
        let (code, data, headers) = await botsRequestWithHeaders("api/bots/\(id)/screen", query: query, timeout: timeout)
        guard code == 200, !data.isEmpty else { return nil }
        let tag = (headers["Etag"] ?? headers["ETag"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return (data, tag)
    }

    /// `MEMORY.md` of the bot; nil when it could not be read.
    func botMemory(_ id: String) async -> String? {
        let (code, data) = await botsRequest("api/bots/\(id)/memory")
        guard (200..<300).contains(code) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `MEMORY.md` and its version; nil when it could not be read.
    func botMemoryFile(_ id: String) async -> BotMemoryFile? {
        let (code, data, headers) = await botsRequestWithHeaders("api/bots/\(id)/memory")
        guard (200..<300).contains(code) else { return nil }
        return BotMemoryFile(text: String(decoding: data, as: UTF8.self), etag: Self.etag(headers))
    }

    /// Saves `MEMORY.md` only if it is still at version `ifMatch` (nil: overwrite whatever is there).
    func saveBotMemory(_ id: String, _ text: String, ifMatch: String?) async -> BotMemorySaveResult {
        var extra: [String: String] = [:]
        if let ifMatch { extra["If-Match"] = ifMatch }
        let (code, data, headers) = await botsRequestWithHeaders("api/bots/\(id)/memory", method: "PUT", body: Data(text.utf8),
                                                                 contentType: "text/markdown; charset=utf-8", headers: extra)
        return Self.memorySaveResult(code: code, data: data, headers: headers)
    }

    nonisolated static func memorySaveResult(code: Int, data: Data, headers: [String: String]) -> BotMemorySaveResult {
        if (200..<300).contains(code) { return .saved(etag: etag(headers)) }
        if code == 409 || code == 412 { return .conflict }
        return .failed(botsErrorMessage(code, data))
    }

    nonisolated static func etag(_ headers: [String: String]) -> String? {
        let tag = headers["ETag"] ?? headers["Etag"] ?? headers["etag"]
        return (tag?.isEmpty ?? true) ? nil : tag
    }

    /// nil on success, else the daemon's message.
    func saveBotMemory(_ id: String, _ text: String) async -> String? {
        let (code, data) = await botsRequest("api/bots/\(id)/memory", method: "PUT", body: Data(text.utf8),
                                             contentType: "text/markdown; charset=utf-8")
        return (200..<300).contains(code) ? nil : Self.botsErrorMessage(code, data)
    }

    /// Scheduled tasks whose destination is this bot.
    func botSchedules(_ id: String) async -> [ScheduledTask] {
        let (code, data) = await botsRequest("api/bots/\(id)/schedules")
        guard (200..<300).contains(code) else { return [] }
        return (try? JSONDecoder().decode(LossyList<ScheduledTask>.self, from: data).items) ?? []
    }

    // MARK: Helper

    func botHelperStatus() async -> BotHelperStatus? {
        let (code, data) = await botsRequest("api/bots/helper")
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotHelperStatus.self, from: data)
    }

    /// Permissions self test: reads the Finder accessibility tree and takes one capture.
    func botHelperTest() async -> BotHelperTestResult? {
        let (code, data) = await botsRequest("api/bots/helper/test", method: "POST", timeout: 45)
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotHelperTestResult.self, from: data)
    }

    // MARK: Live events

    /// Applies a bot event of the stream (sequence 0). False when `type` is not a bot event.
    @discardableResult
    func applyBotEvent(_ type: String, _ ev: [String: Any]) -> Bool {
        switch type {
        case "bot.updated":
            guard let id = ev["bot_id"] as? String else { return true }
            if let i = bots.firstIndex(where: { $0.id == id }) {
                if let s = ev["status"] as? String { bots[i].status = BotStatus(wire: s) }
                bots[i].statusReason = ev["status_reason"] as? String
            }
            // The event carries the status only: a new bot, a renamed one and the pending
            // count come with the list.
            requestBotsRefresh()
        case "bot.journal":
            // A non-object entry (the daemon sends null when it cannot encode one) is ignored:
            // `data(withJSONObject:)` raises on it instead of throwing.
            guard let raw = ev["entry"] as? [String: Any], JSONSerialization.isValidJSONObject(raw),
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let entry = try? JSONDecoder().decode(BotJournalEntry.self, from: data) else { return true }
            botLatestJournal[(ev["bot_id"] as? String) ?? entry.botId] = entry
        case "bot.deleted":
            guard let id = (ev["bot_id"] ?? ev["botId"]) as? String else { return true }
            forgetBot(id)
        case "bots.stopped":
            if let stopped = ev["stopped"] as? Bool { botsStopped = stopped }
        case "bots.screen":
            setScreenHolder(ev["bot_id"] as? String)
        default:
            return false
        }
        return true
    }

    /// Fetches the list again shortly: a burst of events makes one request.
    func requestBotsRefresh() {
        guard botsRefreshTask == nil else { return }
        botsRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            // Cleared before the request: an event that arrives during it asks for a new one.
            self.botsRefreshTask = nil
            await self.refreshBots()
        }
    }

    // MARK: Requests

    private func botsRequest(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
                             contentType: String = "application/json", timeout: TimeInterval = 15,
                             via session: URLSession? = nil) async -> (Int, Data) {
        let (code, data, _) = await botsRequestWithHeaders(path, method: method, query: query, body: body,
                                                           contentType: contentType, timeout: timeout, via: session)
        return (code, data)
    }

    private func botsRequestWithHeaders(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
                                        contentType: String = "application/json",
                                        timeout: TimeInterval = 15,
                                        headers extra: [String: String] = [:],
                                        via session: URLSession? = nil) async -> (Int, Data, [String: String]) {
        var url = baseURL.appendingPathComponent(path)
        if !query.isEmpty, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.queryItems = query
            url = comps.url ?? url
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        for (k, v) in extra { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        // Local daemon: its API token, re-read and retried once after a 401 (I11).
        guard let (data, resp) = try? await daemonData(for: req, via: session),
              let http = resp as? HTTPURLResponse else { return (0, Data(), [:]) }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let k = k as? String, let v = v as? String { headers[k] = v }
        }
        if let tag = http.value(forHTTPHeaderField: "ETag") { headers["ETag"] = tag }
        return (http.statusCode, data, headers)
    }

    /// A second DELETE (another device, a double tap) answers 404: the bot is gone either way.
    nonisolated static func botDeleteSucceeded(_ code: Int) -> Bool {
        (200..<300).contains(code) || code == 404
    }

    /// The refusal of a bots route: status, message and the daemon's stable `code`.
    nonisolated static func botsAPIError(_ code: Int, _ data: Data) -> BotsAPIError {
        BotsAPIError(status: code, message: botsErrorMessage(code, data), code: botsErrorCode(data))
    }

    /// `code` of the daemon's `{"error": "...", "code": "..."}`; nil without one.
    nonisolated static func botsErrorCode(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = obj["code"] as? String, !code.isEmpty else { return nil }
        return code
    }

    /// `{"error": "..."}` of the daemon, else its text, else a generic message.
    nonisolated static func botsErrorMessage(_ code: Int, _ data: Data) -> String {
        if code == 0 { return "Could not reach the daemon" }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let msg = obj["error"] as? String, !msg.isEmpty { return msg }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Request failed (\(code))" : text
    }
}
