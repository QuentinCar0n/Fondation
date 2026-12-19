import Foundation
import Observation

/// The extensions of the connected daemon (`GET /api/extensions`) and their on/off state.
///
/// An older daemon has no extension API: `legacy` is true and the extensions listed in
/// `LegacyExtensions.assumedPresent` count as enabled, so the apps keep showing what they
/// showed before (Jumpspace when `/api/desktop/status` answers, Automations). An extension the
/// daemon does not list yet (it predates the move of that feature into an extension) is also
/// assumed present. Reloaded on connect, on an environment change and on the live
/// `extension.*` notice; there is no polling timer.
@MainActor
@Observable
public final class ExtensionCatalog {
    public static let shared = ExtensionCatalog()

    /// The daemon to read from. Changing it forgets everything (like `AutomationsStore`).
    public weak var api: FondationStoreViewModel? {
        didSet { if oldValue !== api { reset() } }
    }

    public private(set) var extensions: [ExtensionInfo] = []
    /// The daemon answered 404 on `/api/extensions`: it predates extensions.
    public private(set) var legacy = false
    /// True once the daemon answered (either way).
    public private(set) var loaded = false
    public var lastError: String?

    /// Test seam: replaces `daemonData(for:)` (the store's authenticated session).
    var send: ((URLRequest) async throws -> (Data, URLResponse))?
    /// Base URL the current list belongs to.
    private var loadedBase: URL?

    public init() {}

    /// Sample state for previews and tests.
    public init(sample: [ExtensionInfo], legacy: Bool = false) {
        extensions = sample
        self.legacy = legacy
        loaded = true
    }

    private func reset() {
        extensions = []
        legacy = false
        loaded = false
        loadedBase = nil
        lastError = nil
    }

    public func info(_ id: String) -> ExtensionInfo? { extensions.first { $0.id == id } }

    /// Whether the apps show the extension's contributions.
    public func isEnabled(_ id: String) -> Bool {
        if let entry = info(id), !legacy { return entry.enabled }
        return LegacyExtensions.assumedPresent.contains(id)
    }

    /// Whether the Settings > Extensions entry makes sense (the daemon lists its extensions).
    public var hasExtensionsPage: Bool { loaded && !legacy }

    // MARK: Transport

    private func perform(_ req: URLRequest) async -> (Int, Data) {
        do {
            let (data, resp): (Data, URLResponse)
            if let send {
                (data, resp) = try await send(req)
            } else if let api {
                (data, resp) = try await api.daemonData(for: req)
            } else {
                return (0, Data())
            }
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch {
            return (0, Data())
        }
    }

    private func url(_ path: String) -> URL? {
        api.map { $0.baseURL.appendingPathComponent(path) } ?? (send != nil ? URL(string: "http://127.0.0.1")!.appendingPathComponent(path) : nil)
    }

    // MARK: Decoding

    struct ListDTO: Decodable { let extensions: [ExtensionInfo] }

    nonisolated static func decodeList(_ data: Data) -> [ExtensionInfo]? {
        (try? JSONDecoder().decode(ListDTO.self, from: data))?.extensions
    }

    nonisolated static func decodeEntry(_ data: Data) -> ExtensionInfo? {
        if let entry = try? JSONDecoder().decode(ExtensionInfo.self, from: data) { return entry }
        struct Wrapped: Decodable { let `extension`: ExtensionInfo }
        return (try? JSONDecoder().decode(Wrapped.self, from: data))?.extension
    }

    // MARK: Actions

    public func reload() async {
        guard let url = url("api/extensions") else { return }
        let base = api?.baseURL
        if base != loadedBase { extensions = []; legacy = false; loaded = false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        let (code, data) = await perform(req)
        // The daemon changed while the request ran: its answer belongs to the old one.
        guard api?.baseURL == base else { return }
        switch code {
        case 200:
            guard let list = Self.decodeList(data) else { lastError = "Unreadable extension list."; return }
            extensions = list
            legacy = false
            loaded = true
            loadedBase = base
            lastError = nil
        case 404:
            extensions = []
            legacy = true
            loaded = true
            loadedBase = base
            lastError = nil
        case 0:
            lastError = "The daemon is not reachable."
        default:
            lastError = "Request failed (\(code))."
        }
    }

    /// Turns an extension on or off. Throws `.macOnly` when the daemon keeps that switch on the Mac.
    public func setEnabled(_ id: String, _ on: Bool) async throws {
        guard let url = url("api/extensions/\(id)") else { throw ExtensionToggleError.failed(status: 0, message: "No daemon.") }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["enabled": on])
        let (code, data) = await perform(req)
        switch code {
        case 200:
            if let entry = Self.decodeEntry(data) {
                if let i = extensions.firstIndex(where: { $0.id == id }) { extensions[i] = entry } else { extensions.append(entry) }
            } else if let i = extensions.firstIndex(where: { $0.id == id }) {
                extensions[i].enabled = on
            }
        case 403: throw ExtensionToggleError.macOnly
        case 409: throw ExtensionToggleError.policy
        case 404: throw ExtensionToggleError.unknown
        default:
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ExtensionToggleError.failed(status: code, message: text.isEmpty ? "Request failed (\(code))." : text)
        }
    }

    /// Replaces the list (tests and the debug snapshot).
    func apply(_ list: [ExtensionInfo], legacy: Bool = false) {
        extensions = list
        self.legacy = legacy
        loaded = true
    }
}
