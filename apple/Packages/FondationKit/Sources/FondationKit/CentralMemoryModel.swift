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
        case .downloaded, .ready: return "Search by meaning is on, in every language."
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
    public var total: Int { byOrigin.values.reduce(0, +) }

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
    public enum Tab: String, CaseIterable, Sendable { case memories = "Memories", pending = "Pending" }

    public var memories: [CentralMemory] = []
    public var pending: [CentralMemory] = []
    public var activeCount = 0
    public var pendingCount = 0
    public var projects: [String: String] = [:]
    public var config = CentralMemoryConfig()
    public var phase: CentralMemoryModelPhase = .missing
    public var modelBytes: Int64 = 0
    public var loaded = false
    public var unavailable = false
    public var query = ""
    public var tab: Tab = .memories
    public var error: String?
    public var importPreview: CentralMemoryImportPreview?
    public var importing = false
    public var history: [CentralMemory] = []
    /// Hidden after 90 days without use, newest first.
    public var hidden: [CentralMemory] = []
    /// The memories pending corrections would replace, by id.
    var replaced: [String: CentralMemory] = [:]
    @ObservationIgnored private var baseURL: URL?
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    public init() {}

    public static let shared = CentralMemoryModel()

    public func load(_ base: URL) async {
        baseURL = base
        await refresh()
    }

    public func refresh() async {
        var path = "api/memories?status=active&limit=300"
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty, let e = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) { path += "&q=\(e)" }
        guard let obj: [String: AnyCodableValue] = await request(path) else {
            unavailable = !loaded
            loaded = true
            return
        }
        apply(obj)
        if let p: [String: AnyCodableValue] = await request("api/memories?status=pending&limit=100"),
           case .array(let list)? = p["memories"] {
            pending = Self.decode(list)
        }
        // The plain list leaves hidden memories out; only the history has them.
        if let h: [String: AnyCodableValue] = await request("api/memories?status=active&history=true&limit=300"),
           case .array(let list)? = h["memories"] { applyHistory(Self.decode(list)) }
        await loadReplaced()
        unavailable = false
        loaded = true
        if case .downloading = phase { startPolling() }
    }

    /// An older daemon has no `hiddenAt`: nothing is hidden.
    func applyHistory(_ list: [CentralMemory]) {
        hidden = list.filter(\.isHidden).sorted { ($0.hiddenAt ?? 0) > ($1.hiddenAt ?? 0) }
        for m in list { replaced[m.id] = m }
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

    func apply(_ obj: [String: AnyCodableValue]) {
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

    public func add(text: String, scope: String, pinned: Bool = false) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let r: [String: AnyCodableValue]? = await request("api/memories", method: "POST",
                                                           body: ["scope": scope, "text": t, "pinned": pinned])
        if r == nil { error = error ?? "The memory could not be saved." }
        await refresh()
    }

    public func edit(_ m: CentralMemory, text: String) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t != m.text else { return }
        await patch(m, ["text": t])
    }

    public func setPinned(_ m: CentralMemory, _ pinned: Bool) async { await patch(m, ["pinned": pinned]) }

    /// Brings a hidden memory back. The daemon shows a memory again when it is changed: the pin is
    /// sent as it is, so its text and its source stay the same.
    public func restore(_ m: CentralMemory) async {
        if await patch(m, ["pinned": m.pinned]), let i = history.firstIndex(where: { $0.id == m.id }) { history[i].hiddenAt = nil }
    }

    public func delete(_ m: CentralMemory) async {
        let _: [String: AnyCodableValue]? = await request("api/memories/\(m.id)", method: "DELETE")
        memories.removeAll { $0.id == m.id }
        pending.removeAll { $0.id == m.id }
        await refresh()
    }

    public func approve(_ m: CentralMemory) async {
        pending.removeAll { $0.id == m.id }
        let _: [String: AnyCodableValue]? = await request("api/memories/\(m.id)/approve", method: "POST", body: [:])
        await refresh()
    }

    public func reject(_ m: CentralMemory) async {
        pending.removeAll { $0.id == m.id }
        let _: [String: AnyCodableValue]? = await request("api/memories/\(m.id)/reject", method: "POST", body: [:])
        await refresh()
    }

    public func loadHistory(_ m: CentralMemory) async {
        history = []
        guard let obj: [String: AnyCodableValue] = await request("api/memories/\(m.id)/history"),
              case .array(let list)? = obj["memories"] else { return }
        history = Self.decode(list)
    }

    public func update(_ patch: [String: Any]) async {
        guard let obj: [String: AnyCodableValue] = await request("api/memories/config", method: "PUT", body: patch) else { return }
        if let c = obj["config"], let d = try? JSONEncoder().encode(c),
           let cfg = try? JSONDecoder().decode(CentralMemoryConfig.self, from: d) { config = cfg }
        applyModel(obj["model"])
    }

    public func downloadModel() async {
        guard let obj: [String: AnyCodableValue] = await request("api/memories/model/download", method: "POST", body: [:]) else { return }
        applyModel(obj["model"])
        startPolling()
    }

    /// Suit le téléchargement du modèle jusqu'à la fin, sans bloquer la page.
    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                guard let obj: [String: AnyCodableValue] = await self.request("api/memories/config") else { break }
                self.applyModel(obj["model"])
                if case .downloading = self.phase { continue }
                break
            }
            self?.pollTask = nil
        }
    }

    public func previewImport() async {
        importing = true
        defer { importing = false }
        guard let obj: [String: AnyCodableValue] = await request("api/memories/import", method: "POST", body: ["apply": false]) else {
            error = "The import sources could not be read."
            return
        }
        importPreview = Self.report(obj)
    }

    public func applyImport() async {
        importing = true
        defer { importing = false }
        guard let obj: [String: AnyCodableValue] = await request("api/memories/import", method: "POST", body: ["apply": true]) else {
            error = "The import failed."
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
        return CentralMemoryImportPreview(byOrigin: by, added: num("added"), already: num("already"), refused: num("refused"))
    }

    @discardableResult
    private func patch(_ m: CentralMemory, _ body: [String: Any]) async -> Bool {
        let r: [String: AnyCodableValue]? = await request("api/memories/\(m.id)", method: "PATCH", body: body)
        await refresh()
        // After the refresh: a list that loads clears the error.
        if r == nil { error = "The memory could not be changed." }
        return r != nil
    }

    // MARK: Libellés

    /// « You », « Project · Fondation », « Agent », « This chat ».
    public func scopeLabel(_ scope: String) -> String {
        let parts = scope.split(separator: ":", maxSplits: 1).map(String.init)
        switch parts.first {
        case "user": return "You"
        case "project":
            let id = parts.count > 1 ? parts[1] : ""
            return projects[id].map { "Project · \($0)" } ?? "Project"
        case "agent": return "Agent"
        case "thread": return "One chat"
        default: return scope
        }
    }

    public nonisolated static func sourceLabel(_ source: String) -> String {
        switch source {
        case "user": "Added by you"
        case "extraction": "Learned from a chat"
        case "import": "Imported"
        case "": ""
        default: "Saved by an agent"
        }
    }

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
        guard let base = baseURL, let url = URL(string: path, relativeTo: base.hasDirectoryPath ? base : base.appendingPathComponent("")) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (d, r) = try? await DaemonClient.shared.data(for: req) else { return nil }
        guard (r as? HTTPURLResponse)?.statusCode == 200 else {
            if let msg = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["error"] as? String { error = msg }
            return nil
        }
        error = nil
        return try? JSONDecoder().decode(T.self, from: d)
    }
}
