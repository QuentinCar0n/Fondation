import Foundation
import Observation

// `/api/automations` client (docs/automations/SPEC.md section 7) and the state the Mac and iOS
// Automations screens read. Kept apart from `FondationStoreViewModel`: it borrows its base URL,
// session and local token (`daemonData`) and forgets everything when the daemon changes.

public struct AutomationsAPIError: Error, Equatable, Sendable {
    public let status: Int
    public let message: String
}

@MainActor
@Observable
public final class AutomationsStore {
    public static let shared = AutomationsStore()

    public weak var api: FondationStoreViewModel? {
        didSet { if oldValue !== api { reset() } }
    }

    public private(set) var automations: [AutomationSummary] = []
    public private(set) var stopped = false
    public private(set) var templates: [AutomationTemplateInfo] = []
    public private(set) var details: [String: AutomationDetail] = [:]
    public private(set) var runs: [String: [AutomationRunRow]] = [:]
    public private(set) var reports: [String: [AutomationRunItem]] = [:]
    /// False until the first answer (the sidebar hides an unknown section on an old daemon).
    public private(set) var available = false
    public var lastError: String?

    private var loadedBase: URL?

    public init() {}

    /// Sample data for previews and the debug snapshot.
    public init(sample automations: [AutomationSummary], details: [String: AutomationDetail], templates: [AutomationTemplateInfo],
                runs: [String: [AutomationRunRow]] = [:], reports: [String: [AutomationRunItem]] = [:]) {
        self.automations = automations
        self.details = details
        self.templates = templates
        self.runs = runs
        self.reports = reports
        self.available = true
    }

    public var needsReviewTotal: Int { automations.reduce(0) { $0 + $1.needsReview } }

    public func reset() {
        automations = []; details = [:]; runs = [:]; reports = [:]; stopped = false; available = false; loadedBase = nil
    }

    // MARK: Transport

    func request(_ path: String, method: String = "GET", json: Any? = nil, timeout: TimeInterval = 20) async -> (Int, Data) {
        guard let api else { return (0, Data()) }
        var req = URLRequest(url: api.baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let json, let body = try? JSONSerialization.data(withJSONObject: json) {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (data, resp) = try? await api.daemonData(for: req),
              let http = resp as? HTTPURLResponse else { return (0, Data()) }
        return (http.statusCode, data)
    }

    nonisolated static func error(_ code: Int, _ data: Data) -> AutomationsAPIError {
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message: String
        if code == 0 { message = "The daemon is not reachable." }
        else if text.isEmpty { message = "Request failed (\(code))." }
        else { message = text }
        return AutomationsAPIError(status: code, message: message)
    }

    // MARK: Decoding (also used by the tests)

    struct ListDTO: Decodable {
        let automations: [AutomationSummary]
        let stopped: Bool?
    }

    nonisolated static func decodeList(_ data: Data) -> (automations: [AutomationSummary], stopped: Bool)? {
        guard let dto = try? JSONDecoder().decode(ListDTO.self, from: data) else { return nil }
        return (dto.automations, dto.stopped ?? false)
    }

    nonisolated static func decodeDetail(_ data: Data) -> AutomationDetail? {
        try? JSONDecoder().decode(AutomationDetail.self, from: data)
    }

    // MARK: Reads

    /// `GET /api/automations`. 404 (older daemon): the feature is unavailable.
    @discardableResult
    public func load() async -> Bool {
        let base = api?.baseURL
        let (code, data) = await request("api/automations")
        guard api?.baseURL == base else { return false }
        if code == 404 { available = false; automations = []; return false }
        guard (200..<300).contains(code), let list = Self.decodeList(data) else { return false }
        available = true
        loadedBase = base
        if automations != list.automations { automations = list.automations }
        stopped = list.stopped
        return true
    }

    public func loadTemplates() async {
        let (code, data) = await request("api/automations/templates")
        guard (200..<300).contains(code), let list = try? JSONDecoder().decode([AutomationTemplateInfo].self, from: data) else { return }
        templates = list
    }

    @discardableResult
    public func loadDetail(_ id: String) async -> AutomationDetail? {
        let (code, data) = await request("api/automations/\(id)")
        guard (200..<300).contains(code), let d = Self.decodeDetail(data) else {
            if code == 404 { details[id] = nil }
            return nil
        }
        details[id] = d
        if let i = automations.firstIndex(where: { $0.id == id }) { automations[i] = d.automation }
        stopped = d.stopped
        return d
    }

    public func loadRuns(_ id: String) async {
        struct DTO: Decodable { let runs: [AutomationRunRow] }
        let (code, data) = await request("api/automations/\(id)/runs")
        guard (200..<300).contains(code), let dto = try? JSONDecoder().decode(DTO.self, from: data) else { return }
        runs[id] = dto.runs
    }

    public func loadReports(_ id: String) async {
        let (code, data) = await request("api/automations/\(id)/items")
        guard (200..<300).contains(code), let items = try? JSONDecoder().decode([AutomationRunItem].self, from: data) else { return }
        reports[id] = items.filter { $0.hasReport }
    }

    public func runItems(_ id: String, run: String) async -> [AutomationRunItem] {
        struct DTO: Decodable { let items: [AutomationRunItem] }
        let (code, data) = await request("api/automations/\(id)/runs/\(run)")
        guard (200..<300).contains(code), let dto = try? JSONDecoder().decode(DTO.self, from: data) else { return [] }
        return dto.items
    }

    // MARK: Writes

    private func write(_ path: String, method: String = "POST", json: Any? = nil, reload id: String?) async -> AutomationsAPIError? {
        let (code, data) = await request(path, method: method, json: json)
        guard (200..<300).contains(code) else {
            let e = Self.error(code, data)
            lastError = e.message
            return e
        }
        if let id { await loadDetail(id) }
        await load()
        return nil
    }

    public func create(template: String, name: String? = nil, scope: AutomationScope = .all,
                       settings: [String: Any] = [:], trigger: [String: Any] = [:]) async -> Result<AutomationSummary, AutomationsAPIError> {
        var body: [String: Any] = ["template": template]
        if let name, !name.isEmpty { body["name"] = name }
        if let scopeData = try? JSONEncoder().encode(scope), let s = try? JSONSerialization.jsonObject(with: scopeData) { body["scope"] = s }
        if !settings.isEmpty { body["settings"] = settings }
        if !trigger.isEmpty { body["trigger"] = trigger }
        let (code, data) = await request("api/automations", method: "POST", json: body)
        guard (200..<300).contains(code), let a = try? JSONDecoder().decode(AutomationSummary.self, from: data) else {
            return .failure(Self.error(code, data))
        }
        if !automations.contains(where: { $0.id == a.id }) { automations.append(a) }
        await load()
        return .success(a)
    }

    /// `PATCH` with `name`, `enabled`, `scope`, `trigger` (camelCase keys) or `settings` (snake_case).
    @discardableResult
    public func update(_ id: String, patch: [String: Any]) async -> AutomationsAPIError? {
        await write("api/automations/\(id)", method: "PATCH", json: patch, reload: id)
    }

    public func setScope(_ id: String, _ scope: AutomationScope) async -> AutomationsAPIError? {
        guard let data = try? JSONEncoder().encode(scope), let s = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return await update(id, patch: ["scope": s])
    }

    @discardableResult
    public func delete(_ id: String) async -> AutomationsAPIError? {
        let (code, data) = await request("api/automations/\(id)", method: "DELETE")
        guard (200..<300).contains(code) || code == 404 else { return Self.error(code, data) }
        automations.removeAll { $0.id == id }
        details[id] = nil
        return nil
    }

    /// Moves queue rows locally first (drag), then sends the new order.
    public func reorder(_ id: String, from: IndexSet, to: Int) async {
        guard var d = details[id] else { return }
        let keys = AutomationFormat.moved(d.queue.map(\.key), from: from, to: to)
        d.queue = keys.compactMap { k in d.queue.first { $0.key == k } }
        details[id] = d
        _ = await write("api/automations/\(id)/queue/reorder", json: ["order": keys], reload: id)
    }

    public func moveToFront(_ id: String, key: String) async {
        guard let d = details[id] else { return }
        let keys = [key] + d.queue.map(\.key).filter { $0 != key }
        _ = await write("api/automations/\(id)/queue/reorder", json: ["order": keys], reload: id)
    }

    public func remove(_ id: String, key: String) async {
        if var d = details[id] { d.queue.removeAll { $0.key == key }; details[id] = d }
        _ = await write("api/automations/\(id)/queue/\(key)/remove", reload: id)
    }

    public func requeue(_ id: String, key: String) async {
        _ = await write("api/automations/\(id)/queue/\(key)/requeue", reload: id)
    }

    public func refreshQueue(_ id: String) async {
        _ = await write("api/automations/\(id)/queue/refresh", reload: id)
    }

    public func retry(_ id: String, item: String) async {
        _ = await write("api/automations/\(id)/review/\(item)/retry", reload: id)
    }

    public func dismiss(_ id: String, item: String) async {
        if var d = details[id] { d.review.removeAll { $0.id == item }; details[id] = d }
        _ = await write("api/automations/\(id)/review/\(item)/dismiss", reload: id)
    }

    @discardableResult
    public func runNow(_ id: String, limit: Int? = nil) async -> AutomationsAPIError? {
        var body: [String: Any] = ["ignore_window": true]
        if let limit { body["limit"] = limit }
        return await write("api/automations/\(id)/run-now", json: body, reload: id)
    }

    public func stopNight(_ id: String) async {
        _ = await write("api/automations/\(id)/stop", reload: id)
    }

    public func setAllStopped(_ stop: Bool) async {
        _ = await write(stop ? "api/automations/stop" : "api/automations/resume", reload: nil)
    }

    public func markSeen(_ id: String, run: String) async {
        _ = await write("api/automations/\(id)/runs/\(run)/seen", reload: nil)
    }

    // MARK: Reports

    public func reportURL(_ id: String, item: String, pdf: Bool = true) -> URL? {
        api?.baseURL.appendingPathComponent("api/automations/\(id)/items/\(item)/report.\(pdf ? "pdf" : "html")")
    }

    /// Downloads the report to the caches folder for Quick Look; its local URL.
    public func downloadReport(_ id: String, item: AutomationRunItem) async -> URL? {
        let pdf = item.hasPDF
        let (code, data) = await request("api/automations/\(id)/items/\(item.id)/report.\(pdf ? "pdf" : "html")", timeout: 60)
        guard (200..<300).contains(code), !data.isEmpty else {
            lastError = Self.error(code, data).message
            return nil
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FondationAutomationReports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("fix-report-\(item.projectName)-\(item.number).\(pdf ? "pdf" : "html")")
        do {
            try data.write(to: file, options: .atomic)
            return file
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }
}

// The Automations extension's store (plan task 3.9): reset and attached through `ExtensionStores`.
extension AutomationsStore: ExtensionStore {
    public static let extensionId = KnownExtension.automations

    public func attach(_ core: FondationStoreViewModel) {
        if api !== core { api = core }
    }
}
