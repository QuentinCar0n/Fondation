import Foundation
import FondationKit
#if canImport(UIKit)
import UIKit
#endif

// Bureau à distance, routes REST (spec 5.3) : état, réglages (refusés à travers le tunnel) et
// arrêt de toutes les sessions.

/// Permissions du helper sur le Mac.
/// One helper permission the remote desktop needs on the Mac.
public enum DesktopPermissionKind: String, CaseIterable, Sendable, Identifiable {
    case screenRecording, accessibility
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        }
    }

    /// Where the person at the Mac turns it on.
    public var settingsPath: String {
        "System Settings > Privacy & Security > \(title) > Fondation Computer Helper"
    }

    /// What it is for, in a few words.
    public var purpose: String {
        switch self {
        case .screenRecording: "To show the Mac's screen"
        case .accessibility: "To move the pointer and type"
        }
    }
}

public struct DesktopPermissions: Codable, Sendable, Equatable {
    public var screenRecording: Bool
    public var accessibility: Bool

    public init(screenRecording: Bool, accessibility: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }

    enum CodingKeys: String, CodingKey {
        case screenRecording, accessibility
        case screenRecordingSnake = "screen_recording"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        screenRecording = (try? c.decodeIfPresent(Bool.self, forKey: .screenRecording))
            ?? (try? c.decodeIfPresent(Bool.self, forKey: .screenRecordingSnake)) ?? false
        accessibility = (try? c.decodeIfPresent(Bool.self, forKey: .accessibility)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(screenRecording, forKey: .screenRecording)
        try c.encode(accessibility, forKey: .accessibility)
    }

    public var allGranted: Bool { screenRecording && accessibility }

    /// The permissions still off, Screen Recording first.
    public var missing: [DesktopPermissionKind] {
        (screenRecording ? [] : [.screenRecording]) + (accessibility ? [] : [.accessibility])
    }
}

/// Session en cours (`/api/desktop/status`).
public struct DesktopSessionInfo: Decodable, Sendable, Equatable, Identifiable {
    public var id: String
    public var device: String
    public var sinceMs: Int64
    /// `local`, `token` ou `tunnel`.
    public var via: String

    enum CodingKeys: String, CodingKey {
        case id, device, via
        case sinceMs = "since_ms"
    }

    public init(id: String, device: String, sinceMs: Int64, via: String) {
        self.id = id
        self.device = device
        self.sinceMs = sinceMs
        self.via = via
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        device = (try? c.decodeIfPresent(String.self, forKey: .device)) ?? "Device"
        sinceMs = (try? c.decodeIfPresent(Int64.self, forKey: .sinceMs)) ?? 0
        via = (try? c.decodeIfPresent(String.self, forKey: .via)) ?? "local"
    }

    /// Libellé du chemin pour les réglages du Mac.
    public var viaLabel: String {
        switch via {
        case "tunnel": "Fondation Connect"
        case "token": "Network"
        default: "This Mac"
        }
    }
}

/// Appareil appairé autorisé à piloter le Mac par Fondation Connect.
public struct DesktopDevice: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var name: String
    /// `ios`, `ipados`, `macos`… (vide si inconnu).
    public var platform: String
    /// Chaque session attend une réponse sur le Mac (« Ask every time »).
    public var ask: Bool
    /// Date d'autorisation et dernière session, en ms Unix (0 : inconnue, jamais).
    public var addedMs: Int64
    public var lastMs: Int64

    enum CodingKeys: String, CodingKey {
        case id, name, platform, ask
        case addedMs = "added_ms"
        case lastMs = "last_ms"
    }

    public init(id: String, name: String, platform: String = "", ask: Bool = true, addedMs: Int64 = 0, lastMs: Int64 = 0) {
        self.id = id
        self.name = name
        self.platform = platform
        self.ask = ask
        self.addedMs = addedMs
        self.lastMs = lastMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Device"
        platform = (try? c.decodeIfPresent(String.self, forKey: .platform)) ?? ""
        ask = (try? c.decodeIfPresent(Bool.self, forKey: .ask)) ?? true
        addedMs = (try? c.decodeIfPresent(Int64.self, forKey: .addedMs)) ?? 0
        lastMs = (try? c.decodeIfPresent(Int64.self, forKey: .lastMs)) ?? 0
    }

    /// Symbole SF de la plateforme.
    public var symbol: String { DesktopDevice.symbol(platform: platform, name: name) }

    public static func symbol(platform: String, name: String) -> String {
        let p = platform.lowercased(), n = name.lowercased()
        if p.contains("ipad") || n.contains("ipad") { return "ipad" }
        if p.contains("ios") || p.contains("iphone") || n.contains("iphone") { return "iphone" }
        if p.contains("mac") || n.contains("mac") { return "laptopcomputer" }
        if p.contains("vision") { return "visionpro" }
        return "desktopcomputer"
    }

    /// Noms à départager : « iPhone (added Dec 17) » quand un autre appareil porte le même nom.
    public static func displayNames(_ devices: [DesktopDevice]) -> [String: String] {
        var counts: [String: Int] = [:]
        for d in devices { counts[d.name.lowercased(), default: 0] += 1 }
        var out: [String: String] = [:]
        for d in devices {
            if counts[d.name.lowercased(), default: 0] > 1 {
                out[d.id] = d.addedMs > 0 ? "\(d.name) (added \(shortDate(d.addedMs)))" : "\(d.name) (\(d.id.prefix(6)))"
            } else {
                out[d.id] = d.name
            }
        }
        return out
    }

    /// « Dec 17 », fuseau et langue de l'appareil.
    public static func shortDate(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMM d")
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }
}

/// Demande en attente d'une réponse sur le Mac (`requests` de `/api/desktop/status`).
public struct DesktopRequest: Decodable, Sendable, Equatable, Identifiable, Hashable {
    /// Ancienne entrée du même appareil (même nom, autre identité : réinstallation).
    public struct Stale: Decodable, Sendable, Equatable, Hashable {
        public var id: String
        public var name: String
        public var addedMs: Int64
        enum CodingKeys: String, CodingKey {
            case id, name
            case addedMs = "added_ms"
        }
        public init(id: String, name: String, addedMs: Int64 = 0) {
            self.id = id
            self.name = name
            self.addedMs = addedMs
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Device"
            addedMs = (try? c.decodeIfPresent(Int64.self, forKey: .addedMs)) ?? 0
        }
    }

    /// Identifiant de session de la demande.
    public var id: String
    public var name: String
    public var deviceId: String?
    public var platform: String
    public var via: String
    /// Appareil déjà dans la liste (il demande à cause de « Ask every time »).
    public var known: Bool
    /// « Always allow » possible (appareil Fondation Connect).
    public var canAlways: Bool
    public var atMs: Int64
    public var deadlineMs: Int64
    public var stale: Stale?

    enum CodingKeys: String, CodingKey {
        case id, session, name, platform, via, known, stale
        case deviceId = "device_id"
        case canAlways = "can_always"
        case atMs = "at_ms"
        case deadlineMs = "deadline_ms"
    }

    public init(id: String, name: String, deviceId: String? = nil, platform: String = "", via: String = "tunnel",
                known: Bool = false, canAlways: Bool = true, atMs: Int64 = 0, deadlineMs: Int64 = 0, stale: Stale? = nil) {
        self.id = id
        self.name = name
        self.deviceId = deviceId
        self.platform = platform
        self.via = via
        self.known = known
        self.canAlways = canAlways
        self.atMs = atMs
        self.deadlineMs = deadlineMs
        self.stale = stale
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let session = try? c.decodeIfPresent(String.self, forKey: .session) {
            id = session
        } else {
            id = try c.decode(String.self, forKey: .id)
        }
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Device"
        deviceId = try? c.decodeIfPresent(String.self, forKey: .deviceId)
        platform = (try? c.decodeIfPresent(String.self, forKey: .platform)) ?? ""
        via = (try? c.decodeIfPresent(String.self, forKey: .via)) ?? "tunnel"
        known = (try? c.decodeIfPresent(Bool.self, forKey: .known)) ?? false
        canAlways = (try? c.decodeIfPresent(Bool.self, forKey: .canAlways)) ?? (deviceId != nil)
        atMs = (try? c.decodeIfPresent(Int64.self, forKey: .atMs)) ?? 0
        deadlineMs = (try? c.decodeIfPresent(Int64.self, forKey: .deadlineMs)) ?? 0
        stale = try? c.decodeIfPresent(Stale.self, forKey: .stale)
    }

    public var symbol: String { DesktopDevice.symbol(platform: platform, name: name) }

    /// Titre commun à toutes les surfaces (panneau du helper, notification, bandeau, réglages).
    public var title: String { DesktopRequest.title(device: name) }

    public static func title(device: String) -> String {
        let n = device.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(n.isEmpty ? "A device" : n) wants to control this Mac"
    }

    /// Fin de la demande, horloge du Mac.
    public var deadline: Date? {
        deadlineMs > 0 ? Date(timeIntervalSince1970: TimeInterval(deadlineMs) / 1000) : nil
    }
}

/// Réponse à une demande de contrôle.
public enum DesktopDecision: String, Sendable {
    case allowOnce = "allow_once"
    case always
    case deny
}

/// Réponse de `GET /api/desktop/status`.
public struct DesktopStatus: Decodable, Sendable, Equatable {
    public var enabled: Bool
    public var askEachTime: Bool
    /// `connected`, `not_running` ou `unavailable`.
    public var helper: String
    public var permissions: DesktopPermissions?
    public var displays: [DesktopDisplay]
    public var sessions: [DesktopSessionInfo]
    /// Appareils autorisés par Fondation Connect.
    public var devices: [DesktopDevice]
    /// Demandes en attente d'une réponse sur le Mac, la plus récente d'abord.
    public var requests: [DesktopRequest]
    /// Nom du Mac (vide : démon plus ancien).
    public var macName: String
    /// Last "Show on Mac" from a device (`POST /api/desktop/setup/show`), epoch ms; 0: never.
    /// The Mac app opens the remote desktop setup once per new value.
    public var setupAskedMs: Int64 = 0

    enum CodingKeys: String, CodingKey {
        case enabled, helper, permissions, displays, sessions, devices, requests
        case askEachTime = "ask_each_time"
        case macName = "mac_name"
        case setupAskedMs = "setup_asked_ms"
    }

    public init(enabled: Bool, askEachTime: Bool, helper: String, permissions: DesktopPermissions?,
                displays: [DesktopDisplay], sessions: [DesktopSessionInfo],
                devices: [DesktopDevice] = [], requests: [DesktopRequest] = [], macName: String = "") {
        self.enabled = enabled
        self.askEachTime = askEachTime
        self.helper = helper
        self.permissions = permissions
        self.displays = displays
        self.sessions = sessions
        self.devices = devices
        self.requests = requests
        self.macName = macName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        askEachTime = (try? c.decodeIfPresent(Bool.self, forKey: .askEachTime)) ?? true
        helper = (try? c.decodeIfPresent(String.self, forKey: .helper)) ?? "unavailable"
        permissions = try? c.decodeIfPresent(DesktopPermissions.self, forKey: .permissions)
        displays = (try? c.decodeIfPresent([DesktopDisplay].self, forKey: .displays)) ?? []
        sessions = (try? c.decodeIfPresent([DesktopSessionInfo].self, forKey: .sessions)) ?? []
        devices = (try? c.decodeIfPresent([DesktopDevice].self, forKey: .devices)) ?? []
        // Ancien démon : `requests` listait des appareils refusés, sans session ni délai.
        requests = ((try? c.decodeIfPresent([DesktopRequest].self, forKey: .requests)) ?? []).filter { $0.deadlineMs > 0 }
        macName = (try? c.decodeIfPresent(String.self, forKey: .macName)) ?? ""
        setupAskedMs = (try? c.decodeIfPresent(Int64.self, forKey: .setupAskedMs)) ?? 0
    }
}

/// Réglages renvoyés par `PUT /api/desktop/settings`.
public struct DesktopSettings: Decodable, Sendable, Equatable {
    public var enabled: Bool
    public var askEachTime: Bool

    enum CodingKeys: String, CodingKey {
        case enabled
        case askEachTime = "ask_each_time"
    }
}

public enum DesktopSettingsError: Error, Equatable, Sendable {
    /// 403 : réglage refusé à travers le tunnel (seulement sur le Mac).
    case forbidden
    /// 404 : démon sans bureau à distance.
    case unsupported
    case failed(String)

    public var message: String {
        switch self {
        case .forbidden: "Remote desktop can only be changed on the Mac itself."
        case .unsupported: "This version of Fondation's daemon has no remote desktop."
        case .failed(let m): m
        }
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// État du bureau à distance. `nil` : démon injoignable ou sans la route.
    func desktopStatus() async -> DesktopStatus? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/desktop/status"))
        req.timeoutInterval = 10
        guard let (d, resp) = try? await daemonData(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(DesktopStatus.self, from: d)
    }

    /// Change l'interrupteur, « ask on connect » ou la liste des appareils autorisés. Couper
    /// `enabled` termine toutes les sessions ; retirer un appareil termine les siennes.
    func updateDesktopSettings(enabled: Bool? = nil, askEachTime: Bool? = nil,
                               allowDevice: DesktopDevice? = nil, revokeDevice: String? = nil,
                               deviceAsk: (id: String, ask: Bool)? = nil) async -> Result<DesktopSettings, DesktopSettingsError> {
        var body: [String: Any] = [:]
        if let enabled { body["enabled"] = enabled }
        if let askEachTime { body["ask_each_time"] = askEachTime }
        if let allowDevice {
            body["allow_device"] = ["id": allowDevice.id, "name": allowDevice.name, "platform": allowDevice.platform, "ask": allowDevice.ask]
        }
        if let revokeDevice { body["revoke_device"] = revokeDevice }
        if let deviceAsk { body["device_ask"] = ["id": deviceAsk.id, "ask": deviceAsk.ask] }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/desktop/settings"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (d, resp) = try await daemonData(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200..<300:
                guard let s = try? JSONDecoder().decode(DesktopSettings.self, from: d) else {
                    return .failure(.failed("Unexpected answer from the daemon."))
                }
                return .success(s)
            case 403: return .failure(.forbidden)
            case 404: return .failure(.unsupported)
            default:
                let text = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .failure(.failed(text.isEmpty ? "The daemon answered \(code)." : text))
            }
        } catch {
            return .failure(.failed(error.localizedDescription))
        }
    }

    /// Répond à une demande de contrôle (sur le Mac seulement : refusé à travers le tunnel).
    /// `replace` : ancienne entrée du même appareil à retirer avec « Always allow ».
    /// `false` : déjà répondue, expirée ou démon injoignable.
    @discardableResult
    func answerDesktopRequest(_ id: String, _ decision: DesktopDecision, replace: String? = nil) async -> Bool {
        var body: [String: Any] = ["session": id, "decision": decision.rawValue]
        if let replace { body["replace"] = replace }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/desktop/requests/answer"))
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (_, resp) = try? await daemonData(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    /// Termine toutes les sessions de bureau à distance.
    @discardableResult
    func stopDesktopSessions() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/desktop/stop"))
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        guard let (_, resp) = try? await daemonData(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    /// Flux du bureau du Mac, à travers la session du store (jeton local ou tunnel). À travers
    /// Fondation Connect, Face ID ou Touch ID d'abord (`PresenceClient`), au lieu d'un clic sur
    /// le Mac.
    func desktopStream(device: String? = nil) -> DesktopStream {
        let host = DesktopStream.connectHost(base: baseURL) { AccountStore.shared.relayHost(port: $0) }
        let prover: DesktopStream.Prover? = host.map { h in
            let client = presenceClient(hostId: h.id)
            let mac = h.name
            return { try await client.prove(purpose: "desktop", macName: mac) }
        }
        return DesktopStream(session: session, base: baseURL, device: device ?? Self.desktopDeviceName, prover: prover)
    }

    /// Preuve de présence auprès du démon de ce store, avec la clé du Secure Enclave pour ce Mac.
    func presenceClient(hostId: String) -> PresenceClient {
        let base = baseURL
        let send: @MainActor (URLRequest) async throws -> (Data, URLResponse) = { [weak self] req in
            guard let self else { throw URLError(.cancelled) }
            return try await self.daemonData(for: req)
        }
        return PresenceClient(hostId: hostId) { path, body in
            var req = URLRequest(url: base.appendingPathComponent(path))
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (d, resp) = try await send(req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, d)
        }
    }

    /// Revoke sur le Mac : le démon oublie la clé de présence de l'appareil
    /// (`DELETE /api/presence/{device_id}`, jeton du Mac seulement).
    @discardableResult
    func forgetPresenceKey(deviceId: String) async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/presence").appendingPathComponent(deviceId))
        req.httpMethod = "DELETE"
        req.timeoutInterval = 10
        guard let (_, resp) = try? await daemonData(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    /// Nom de cet appareil montré sur le Mac.
    static var desktopDeviceName: String {
        #if canImport(UIKit)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #endif
    }
}
