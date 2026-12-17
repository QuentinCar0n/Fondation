import Foundation
#if canImport(UIKit)
import UIKit
#endif

// Bureau à distance, routes REST (spec 5.3) : état, réglages (refusés à travers le tunnel) et
// arrêt de toutes les sessions.

/// Permissions du helper sur le Mac.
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

/// Appareil appairé autorisé à piloter le Mac par Fondation Connect, ou qui l'a demandé.
public struct DesktopDevice: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Device"
    }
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
    /// Appareils refusés faute d'autorisation, le plus récent d'abord.
    public var requests: [DesktopDevice]

    enum CodingKeys: String, CodingKey {
        case enabled, helper, permissions, displays, sessions, devices, requests
        case askEachTime = "ask_each_time"
    }

    public init(enabled: Bool, askEachTime: Bool, helper: String, permissions: DesktopPermissions?,
                displays: [DesktopDisplay], sessions: [DesktopSessionInfo],
                devices: [DesktopDevice] = [], requests: [DesktopDevice] = []) {
        self.enabled = enabled
        self.askEachTime = askEachTime
        self.helper = helper
        self.permissions = permissions
        self.displays = displays
        self.sessions = sessions
        self.devices = devices
        self.requests = requests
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
        requests = (try? c.decodeIfPresent([DesktopDevice].self, forKey: .requests)) ?? []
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
                               allowDevice: DesktopDevice? = nil, revokeDevice: String? = nil) async -> Result<DesktopSettings, DesktopSettingsError> {
        var body: [String: Any] = [:]
        if let enabled { body["enabled"] = enabled }
        if let askEachTime { body["ask_each_time"] = askEachTime }
        if let allowDevice { body["allow_device"] = ["id": allowDevice.id, "name": allowDevice.name] }
        if let revokeDevice { body["revoke_device"] = revokeDevice }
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

    /// Flux du bureau du Mac, à travers la session du store (jeton local ou tunnel).
    func desktopStream(device: String? = nil) -> DesktopStream {
        DesktopStream(session: session, base: baseURL, device: device ?? Self.desktopDeviceName)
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
