import Foundation
import Observation

// Mémoire centrale (#15) : souvenirs partagés par tous les agents, tous les fournisseurs et
// l'utilisateur. Le démon garde tout (crates/fondation-memory, routes /api/memories/*) ; cette
// page liste, cherche, approuve les souvenirs en attente, modifie, épingle, supprime et importe.

public struct CentralMemory: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var scope: String
    public var kind: String
    public var text: String
    public var subject: String
    public var source: String
    public var status: String
    public var validFrom: Int64
    public var validTo: Int64?
    public var supersededBy: String?
    /// A pending correction: the memory it closes once approved.
    public var replaces: String?
    /// Set when nobody used it for 90 days: agents no longer get it, nothing is deleted.
    public var hiddenAt: Int64?
    public var pinned: Bool
    public var createdAt: Int64
    public var updatedAt: Int64
    public var useCount: Int

    public init(id: String, scope: String, kind: String = "semantic", text: String, subject: String = "",
                source: String = "user", status: String = "active", validFrom: Int64 = 0, validTo: Int64? = nil,
                supersededBy: String? = nil, replaces: String? = nil, hiddenAt: Int64? = nil, pinned: Bool = false, createdAt: Int64 = 0, updatedAt: Int64 = 0, useCount: Int = 0) {
        self.id = id; self.scope = scope; self.kind = kind; self.text = text; self.subject = subject
        self.source = source; self.status = status; self.validFrom = validFrom; self.validTo = validTo
        self.supersededBy = supersededBy; self.replaces = replaces; self.hiddenAt = hiddenAt; self.pinned = pinned; self.createdAt = createdAt
        self.updatedAt = updatedAt; self.useCount = useCount
    }

    enum CodingKeys: String, CodingKey {
        case id, scope, kind, text, subject, source, status, validFrom, validTo, supersededBy, replaces, hiddenAt, pinned, createdAt, updatedAt, useCount
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        scope = try c.decode(String.self, forKey: .scope)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "semantic"
        text = try c.decode(String.self, forKey: .text)
        subject = (try? c.decode(String.self, forKey: .subject)) ?? ""
        source = (try? c.decode(String.self, forKey: .source)) ?? ""
        status = (try? c.decode(String.self, forKey: .status)) ?? "active"
        validFrom = (try? c.decode(Int64.self, forKey: .validFrom)) ?? 0
        validTo = try? c.decodeIfPresent(Int64.self, forKey: .validTo)
        supersededBy = try? c.decodeIfPresent(String.self, forKey: .supersededBy)
        replaces = try? c.decodeIfPresent(String.self, forKey: .replaces)
        hiddenAt = try? c.decodeIfPresent(Int64.self, forKey: .hiddenAt)
        pinned = (try? c.decode(Bool.self, forKey: .pinned)) ?? false
        createdAt = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
        updatedAt = (try? c.decode(Int64.self, forKey: .updatedAt)) ?? 0
        useCount = (try? c.decode(Int.self, forKey: .useCount)) ?? 0
    }

    public var isPending: Bool { status == "pending" }
    /// Remplacé par un souvenir plus récent (historique).
    public var isHistory: Bool { validTo != nil }
    /// Out of use for 90 days, still true, and back as soon as the person asks.
    public var isHidden: Bool { hiddenAt != nil && validTo == nil }
}

public struct CentralMemoryConfig: Codable, Equatable, Sendable {
    public var inject: Bool
    public var budgetTokens: Int
    public var extract: Bool

    public init(inject: Bool = true, budgetTokens: Int = 1500, extract: Bool = true) {
        self.inject = inject; self.budgetTokens = budgetTokens; self.extract = extract
    }
}

/// État du modèle d'embeddings, `{"state":"downloading","done":1,"total":2}`.
public enum CentralMemoryModelPhase: Equatable, Sendable {
    case missing, downloading(done: Int64, total: Int64), downloaded, ready, failed(String), unavailable

    init(_ v: AnyCodableValue?) {
        guard case .object(let o)? = v, case .string(let s)? = o["state"] else { self = .missing; return }
        func num(_ k: String) -> Int64 { if case .number(let n)? = o[k] { return Int64(exactly: n.rounded()) ?? 0 }; return 0 }
        switch s {
        case "downloading": self = .downloading(done: num("done"), total: num("total"))
        case "downloaded": self = .downloaded
        case "ready": self = .ready
        case "failed":
            if case .string(let e)? = o["error"] { self = .failed(e) } else { self = .failed("") }
        case "unavailable": self = .unavailable
        default: self = .missing
        }
    }

    /// Ligne lisible : « Keyword search only until the model is downloaded (118 MB) ».
    public func line(totalBytes: Int64) -> String {
        let mb = max(1, Int((Double(totalBytes) / 1_000_000).rounded()))
        switch self {
        case .missing: return "Keyword search only. The meaning model (\(mb) MB) is not downloaded yet."
        case .downloading(let d, let t):
            let pct = t > 0 ? Int(Double(d) * 100 / Double(t)) : 0
            return "Downloading the meaning model… \(pct)%"
        case .downloaded: return "Loading the meaning model…"
        case .ready: return "Search by meaning is on, in every language."
        case .failed(let e): return e.isEmpty ? "The model download failed." : "The model download failed: \(e)"
        case .unavailable: return "Search by meaning is not available on this Mac. Memory finds notes by their words only."
        }
    }

    public var progress: Double? {
        if case .downloading(let d, let t) = self, t > 0 { return Double(d) / Double(t) }
        return nil
    }

    public var canDownload: Bool {
        switch self {
        case .missing, .failed: true
        default: false
        }
    }
}

public struct CentralMemoryImportPreview: Equatable, Sendable {
    public var byOrigin: [String: Int]
    public var added: Int
    public var already: Int
    public var refused: Int
    /// Files of projects Fondation does not know, and lines past the limit of one file.
    public var skipped = 0
    /// Imported before, and no longer in their file.
    public var closed = 0
    public var total: Int { byOrigin.values.reduce(0, +) }

    /// What did not come in, or went away: « 2 refused · 3 left out », nil when there is nothing to say.
    public var leftOut: String? {
        let parts = [(refused, "refused"), (skipped, "left out"), (closed, "no longer in the files")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public static func origin(_ o: String) -> String {
        switch o {
        case "claude-memory": "Claude Code memory"
        case "claude-md": "CLAUDE.md"
        case "agents-md": "AGENTS.md"
        case "fondation-memory-md": "Project MEMORY.md"
        case "fondation-notes": "Session notes"
        case "bot-memory": "Bot memory"
        default: o
        }
    }
}

@MainActor
@Observable
public final class CentralMemoryModel {
    /// Why the page has no list to show.
    public enum Problem: Equatable, Sendable { case unreachable, outdated, limited, failed(String) }

    public enum Tab: String, CaseIterable, Sendable { case memories = "Memories", pending = "Pending" }

    public var memories: [CentralMemory] = []
    public var pending: [CentralMemory] = []
    public var activeCount = 0
    public var pendingCount = 0
    public var projects: [String: String] = [:]
    /// Names of the bots and titles of the chats, by `agent:<id>` and `thread:<id>`.
    var names: [String: String] = [:]
    /// Why nothing is learned from chats at the moment.
    public private(set) var learningProblem: String?
    public var config = CentralMemoryConfig()
    public var phase: CentralMemoryModelPhase = .missing
    public var modelBytes: Int64 = 0
    public var loaded = false
    public private(set) var problem: Problem?
    public var query = ""
    public var tab: Tab = .memories
    public var error: String?
    public var importPreview: CentralMemoryImportPreview?
    public var importing = false
    public var history: [CentralMemory] = []
    /// Hidden after 90 days without use, newest first.
    public var hidden: [CentralMemory] = []
    /// Replaced, or marked no longer true, newest first.
    public var past: [CentralMemory] = []
    /// What took the place of a past memory, by its id.
    var newer: [String: String] = [:]
    /// The memories pending corrections would replace, by id.
    var replaced: [String: CentralMemory] = [:]
    /// Rows asked for; « Show more » asks for more.
    private var limit = CentralMemoryModel.page
    static let page = 300
    /// The counts and the settings came from this Mac.
    private var summarized = false
    @ObservationIgnored private var lastProblem: Problem?
    @ObservationIgnored private var baseURL: URL?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// The pages that are open, told when the daemon says the memories changed.
    @ObservationIgnored private var pages: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// Tests answer in place of the daemon with their own session.
    @ObservationIgnored private let session: URLSession?

    public init(session: URLSession? = nil) { self.session = session }

    public static let shared = CentralMemoryModel()

    public func load(_ base: URL) async {
        use(base)
        await refresh()
    }

    /// Loads the lists, then reads them again each time the daemon says they changed, until the page closes.
    func follow(_ base: URL) async {
        let id = UUID()
        let (changes, page) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        pages[id] = page
        defer { pages[id] = nil }
        await load(base)
        for await _ in changes { await refresh() }
    }

    /// `memories.updated` of the daemon at `base`, or, without an event, its stream that is back after a cut.
    func changed(on base: URL, _ event: [String: Any] = [:]) {
        guard base == baseURL else { return }
        if summarized {
            if let n = event["active"] as? NSNumber { activeCount = n.intValue }
            if let n = event["pending"] as? NSNumber { pendingCount = n.intValue }
        }
        for page in pages.values { page.yield() }
    }

    /// Another Mac: nothing of the one before stays on the page.
    private func use(_ base: URL) {
        guard base != baseURL else { return }
        defer { baseURL = base }
        guard baseURL != nil else { return }
        pollTask?.cancel()
        pollTask = nil
        memories = []; pending = []; hidden = []; past = []; history = []; replaced = [:]; newer = [:]
        projects = [:]; names = [:]
        activeCount = 0; pendingCount = 0
        config = CentralMemoryConfig(); phase = .missing; modelBytes = 0
        importPreview = nil; learningProblem = nil; error = nil; problem = nil
        limit = Self.page
        loaded = false; summarized = false
    }

    /// The counts and the settings only, for the Memory row of Settings.
    public func loadSummary(_ base: URL) async {
        use(base)
        guard var obj: [String: AnyCodableValue] = await request("api/memories?status=pending&limit=1") else { return }
        obj["memories"] = nil
        apply(obj)
    }

    /// The Memory row of Settings: what waits for the person first, then the state. Nil until the Mac answers.
    public var rowValue: String? {
        guard summarized else { return nil }
        if pendingCount > 0 { return "\(pendingCount) to review" }
        return config.inject || config.extract ? "On" : "Off"
    }

    public func refresh() async {
        let base = baseURL
        var path = "api/memories?status=active&limit=\(limit)"
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty, let e = q.addingPercentEncoding(withAllowedCharacters: Self.queryCharacters) { path += "&q=\(e)" }
        guard let obj: [String: AnyCodableValue] = await request(path) else {
            guard base == baseURL, !Task.isCancelled else { return }
            // A list that is already there stays, with the reason above it.
            if loaded, problem == nil { error = Self.line(lastProblem) } else { problem = lastProblem ?? .unreachable; error = nil }
            return
        }
        apply(obj)
        if let p: [String: AnyCodableValue] = await request("api/memories?status=pending&limit=100"),
           case .array(let list)? = p["memories"] {
            pending = Self.decode(list)
            addNames(p)
        }
        // The plain list leaves hidden memories out.
        if let h: [String: AnyCodableValue] = await request("api/memories?status=active&hidden=true&limit=\(limit)"),
           case .array(let list)? = h["memories"] {
            applyHistory(Self.decode(list))
            addNames(h)
        }
        if let c: [String: AnyCodableValue] = await request("api/memories?status=active&closed=true&limit=\(limit)") { applyPast(c) }
        await loadReplaced()
        guard base == baseURL else { return }
        problem = nil
        loaded = true
        switch phase {
        case .downloading, .downloaded: startPolling()
        default: break
        }
    }

    /// The daemon had as many rows as were asked for: there may be more.
    public var hasMore: Bool { memories.count >= limit }

    public func showMore() async {
        limit += Self.page
        await refresh()
    }

    /// `&`, `+` and `=` have a meaning in a query: only letters, digits and `-._~` stay as they are.
    private static let queryCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// What a failure says to the person.
    public nonisolated static func line(_ p: Problem?) -> String {
        switch p {
        case nil, .unreachable: "Your Mac cannot be reached."
        case .outdated: "The memory store is not available on this Mac yet. Update Fondation to use it."
        case .limited: "This device needs full access to your Mac for memories."
        case .failed(let why): why
        }
    }

    /// An older daemon has no `hiddenAt`: nothing is hidden.
    func applyHistory(_ list: [CentralMemory]) {
        hidden = list.filter(\.isHidden).sorted { ($0.hiddenAt ?? 0) > ($1.hiddenAt ?? 0) }
        for m in list { replaced[m.id] = m }
    }

    /// An older daemon does not know `closed` and sends the memories in use: none is past.
    private func applyPast(_ obj: [String: AnyCodableValue]) {
        guard case .array(let list)? = obj["memories"] else { return }
        past = Self.decode(list).filter(\.isHistory)
        newer = [:]
        if case .object(let n)? = obj["newer"] { newer = n.compactMapValues { if case .string(let s) = $0 { return s }; return nil } }
        addNames(obj)
    }

    /// The history above has most of them; a store past its limit is asked for the others.
    private func loadReplaced() async {
        for m in pending {
            guard let id = m.replaces, replacedText(m) == nil else { continue }
            if let obj: [String: AnyCodableValue] = await request("api/memories/\(m.id)/history"),
               case .array(let list)? = obj["memories"],
               let old = Self.decode(list).first(where: { $0.id == id }) { replaced[id] = old }
        }
    }

    /// What a pending correction replaces, nil when it replaces nothing or the memory is gone.
    func replacedText(_ m: CentralMemory) -> String? {
        guard let id = m.replaces else { return nil }
        return (memories.first { $0.id == id } ?? replaced[id])?.text
    }

    private func addNames(_ obj: [String: AnyCodableValue]) {
        guard case .object(let n)? = obj["names"] else { return }
        for (k, v) in n { if case .string(let name) = v { names[k] = name } }
    }

    func apply(_ obj: [String: AnyCodableValue]) {
        summarized = true
        addNames(obj)
        applyLearning(obj)
        if case .array(let list)? = obj["memories"] { memories = Self.decode(list) }
        if case .object(let c)? = obj["counts"] {
            if case .number(let n)? = c["active"] { activeCount = Int(n) }
            if case .number(let n)? = c["pending"] { pendingCount = Int(n) }
        }
        if case .object(let p)? = obj["projects"] {
            projects = p.compactMapValues { if case .string(let s) = $0 { return s }; return nil }
        }
        if let c = obj["config"], let d = try? JSONEncoder().encode(c),
           let cfg = try? JSONDecoder().decode(CentralMemoryConfig.self, from: d) { config = cfg }
        applyModel(obj["model"])
    }

    /// `{"failedAt":…,"reason":"…"}` after a pass that could not run, null once one works.
    private func applyLearning(_ obj: [String: AnyCodableValue]) {
        guard let l = obj["learning"] else { return }
        if case .object(let o) = l, case .string(let why)? = o["reason"], !why.isEmpty { learningProblem = why } else { learningProblem = nil }
    }

    private func applyModel(_ v: AnyCodableValue?) {
        guard case .object(let m)? = v else { return }
        phase = CentralMemoryModelPhase(m["phase"])
        if case .number(let n)? = m["totalBytes"] { modelBytes = Int64(n) }
    }

    static func decode(_ list: [AnyCodableValue]) -> [CentralMemory] {
        guard let d = try? JSONEncoder().encode(list) else { return [] }
        return (try? JSONDecoder().decode([CentralMemory].self, from: d)) ?? []
    }

    // MARK: Actions

    /// Nil once it is saved, else why it is not.
    public func add(text: String, scope: String, pinned: Bool = false) async -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        guard await done("api/memories", "POST", ["scope": scope, "text": t, "pinned": pinned]) else { return Self.line(lastProblem) }
        await refresh()
        return nil
    }

    /// Nil once it is changed, else why it is not.
    public func edit(_ m: CentralMemory, text: String) async -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t != m.text else { return nil }
        guard await done("api/memories/\(m.id)", "PATCH", ["text": t]) else { return Self.line(lastProblem) }
        await refresh()
        return nil
    }

    public func setPinned(_ m: CentralMemory, _ pinned: Bool) async { await patch(m, ["pinned": pinned]) }

    /// Brings a hidden memory back. The daemon shows a memory again when it is changed: the pin is
    /// sent as it is, so its text and its source stay the same.
    public func restore(_ m: CentralMemory) async {
        if await patch(m, ["pinned": m.pinned]), let i = history.firstIndex(where: { $0.id == m.id }) { history[i].hiddenAt = nil }
    }

    /// Agents get a hidden or a past memory again. The one that took its place becomes past.
    func useAgain(_ m: CentralMemory) async {
        guard m.isHistory else { return await restore(m) }
        if await act("api/memories/\(m.id)/approve", "POST", [:]), history.contains(where: { $0.id == m.id }) { await loadHistory(m) }
    }

    public func delete(_ m: CentralMemory) async {
        let open = history.contains { $0.id == m.id }
        if await act("api/memories/\(m.id)", "DELETE"), open {
            // The versions it replaced went with it.
            if let rest = history.first(where: { !$0.isHistory && $0.id != m.id }) { await loadHistory(rest) } else { history = [] }
        }
    }

    /// What a deletion does, asked before it: agents still read this memory, older versions go with it.
    func deletionLine(_ m: CentralMemory) -> String {
        var parts: [String] = []
        if !m.isHistory, !m.isHidden { parts.append("Agents stop reading it on their next turn.") }
        if (past + history).contains(where: { $0.supersededBy == m.id }) { parts.append("The versions it replaced are deleted too.") }
        return (parts + ["This cannot be undone."]).joined(separator: " ")
    }

    public func approve(_ m: CentralMemory) async {
        await act("api/memories/\(m.id)/approve", "POST", [:])
    }

    public func reject(_ m: CentralMemory) async {
        await act("api/memories/\(m.id)/reject", "POST", [:])
    }

    /// Everything of one project, bot or chat.
    public func forget(scope: String) async {
        guard let e = scope.addingPercentEncoding(withAllowedCharacters: Self.queryCharacters) else { return }
        await act("api/memories?scope=\(e)", "DELETE")
    }

    /// Every memory as the daemon exports it, nil when it cannot.
    public func export() async -> Data? {
        guard let d = await data("api/memories/export") else { error = Self.line(lastProblem); return nil }
        return d
    }

    /// Sends a change, reads the lists again, then says why it failed: a list that loads clears the error.
    @discardableResult
    private func act(_ path: String, _ method: String, _ body: [String: Any]? = nil) async -> Bool {
        let ok = await done(path, method, body)
        let why = ok ? nil : Self.line(lastProblem)
        await refresh()
        if let why { error = why }
        return ok
    }

    private func done(_ path: String, _ method: String, _ body: [String: Any]? = nil) async -> Bool {
        await data(path, method: method, body: body) != nil
    }

    public func loadHistory(_ m: CentralMemory) async {
        history = []
        guard let obj: [String: AnyCodableValue] = await request("api/memories/\(m.id)/history"),
              case .array(let list)? = obj["memories"] else { return }
        history = Self.decode(list)
    }

    public func update(_ patch: [String: Any]) async {
        guard let obj: [String: AnyCodableValue] = await request("api/memories/config", method: "PUT", body: patch) else { error = Self.line(lastProblem); return }
        if let c = obj["config"], let d = try? JSONEncoder().encode(c),
           let cfg = try? JSONDecoder().decode(CentralMemoryConfig.self, from: d) { config = cfg }
        applyModel(obj["model"])
    }

    public func downloadModel() async {
        guard let obj: [String: AnyCodableValue] = await request("api/memories/model/download", method: "POST", body: [:]) else { error = Self.line(lastProblem); return }
        applyModel(obj["model"])
        startPolling()
    }

    /// Suit le téléchargement du modèle jusqu'à la fin, sans bloquer la page.
    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            // A downloaded model loads in a few seconds; one that never does is not asked about forever.
            var loads = 30
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                guard let obj: [String: AnyCodableValue] = await self.request("api/memories/config") else { break }
                self.applyModel(obj["model"])
                if case .downloading = self.phase { continue }
                if case .downloaded = self.phase, loads > 0 { loads -= 1; continue }
                break
            }
            self?.pollTask = nil
        }
    }

    public func previewImport() async {
        importing = true
        defer { importing = false }
        guard let obj: [String: AnyCodableValue] = await request("api/memories/import", method: "POST", body: ["apply": false]) else {
            error = Self.line(lastProblem)
            return
        }
        importPreview = Self.report(obj)
    }

    public func applyImport() async {
        importing = true
        defer { importing = false }
        guard let obj: [String: AnyCodableValue] = await request("api/memories/import", method: "POST", body: ["apply": true]) else {
            error = Self.line(lastProblem)
            return
        }
        importPreview = Self.report(obj)
        await refresh()
    }

    static func report(_ obj: [String: AnyCodableValue]) -> CentralMemoryImportPreview {
        func num(_ k: String) -> Int { if case .number(let n)? = obj[k] { return Int(n) }; return 0 }
        var by: [String: Int] = [:]
        if case .object(let o)? = obj["byOrigin"] {
            for (k, v) in o { if case .number(let n) = v { by[k] = Int(n) } }
        }
        return CentralMemoryImportPreview(byOrigin: by, added: num("added"), already: num("already"), refused: num("refused"),
                                          skipped: num("skipped"), closed: num("closed"))
    }

    @discardableResult
    private func patch(_ m: CentralMemory, _ body: [String: Any]) async -> Bool {
        await act("api/memories/\(m.id)", "PATCH", body)
    }

    // MARK: Libellés

    /// « You », « Project · Fondation », « Bot · Karla », « Chat · Release notes ».
    public func scopeLabel(_ scope: String) -> String {
        let parts = scope.split(separator: ":", maxSplits: 1).map(String.init)
        switch parts.first {
        case "user": return "You"
        case "project":
            let id = parts.count > 1 ? parts[1] : ""
            return projects[id].map { "Project · \($0)" } ?? "Removed project"
        case "agent": return names[scope].map { "Bot · \($0)" } ?? "Agent"
        case "thread": return names[scope].map { "Chat · \($0)" } ?? "One chat"
        default: return scope
        }
    }

    /// Where a memory comes from: the person, a file, or a chat by its title.
    public func sourceLabel(_ source: String) -> String {
        if let file = source.split(separator: ":", maxSplits: 1).last, source.hasPrefix("import:") {
            return "Imported from \(CentralMemoryImportPreview.origin(String(file)))"
        }
        switch source {
        case "user": return "Added by you"
        case "": return ""
        default: return names["thread:\(source)"].map { "From \($0)" } ?? "Saved by an agent"
        }
    }

    /// The chat a memory comes from, when it still exists.
    public func chat(of m: CentralMemory) -> String? { names["thread:\(m.source)"] == nil ? nil : m.source }

    /// Souvenirs groupés par portée, l'utilisateur d'abord, puis les projets par nom.
    public var grouped: [(scope: String, items: [CentralMemory])] {
        let dict = Dictionary(grouping: memories, by: \.scope)
        func rank(_ s: String) -> Int {
            if s == "user" { return 0 }
            if s.hasPrefix("project:") { return 1 }
            if s.hasPrefix("agent:") { return 2 }
            return 3
        }
        return dict.keys.sorted { a, b in
            rank(a) != rank(b) ? rank(a) < rank(b) : scopeLabel(a) < scopeLabel(b)
        }.map { k in
            (k, dict[k]!.sorted { ($0.pinned ? 0 : 1, -$0.updatedAt) < ($1.pinned ? 0 : 1, -$1.updatedAt) })
        }
    }

    // MARK: Réseau

    private func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil) async -> T? {
        guard let d = await data(path, method: method, body: body) else { return nil }
        guard let v = try? JSONDecoder().decode(T.self, from: d) else { lastProblem = .outdated; return nil }
        return v
    }

    /// Nil when it failed, with the reason in `lastProblem`. An answer of the Mac shown before is dropped.
    private func data(_ path: String, method: String = "GET", body: [String: Any]? = nil) async -> Data? {
        guard let base = baseURL, let url = URL(string: path, relativeTo: base.hasDirectoryPath ? base : base.appendingPathComponent("")) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let answer = try? await DaemonClient.shared.data(for: req, via: session)
        guard base == baseURL else { return nil }
        guard let (d, r) = answer, let status = (r as? HTTPURLResponse)?.statusCode else {
            lastProblem = .unreachable
            return nil
        }
        guard status == 200 else {
            let said = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["error"] as? String
            lastProblem = switch status {
            case 401, 403: .limited
            // The route itself is missing; a memory that is gone says so.
            case 404 where said == nil, 405: .outdated
            default: .failed(said ?? "The Mac answered with an error (\(status)).")
            }
            return nil
        }
        error = nil
        return d
    }
}
