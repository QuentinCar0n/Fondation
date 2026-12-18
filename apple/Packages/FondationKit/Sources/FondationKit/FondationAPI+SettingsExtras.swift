import Foundation

/// Ligne de l'arbre « Live Processes » (`/api/diagnostics/processes`).
public struct DiagProcess: Codable, Identifiable, Sendable, Equatable, Hashable {
    public var id: UInt32 { pid }
    public let pid: UInt32
    public let ppid: UInt32
    public let cpu: Double
    public let rssKb: UInt64
    public let elapsed: String
    public let command: String

    enum CodingKeys: String, CodingKey {
        case pid, ppid, cpu, elapsed, command
        case rssKb = "rss_kb"
    }
}

public struct DiagProcessTree: Codable, Sendable, Equatable {
    public let serverPid: UInt32
    public let processes: [DiagProcess]
    enum CodingKeys: String, CodingKey {
        case serverPid = "server_pid"
        case processes
    }
}

/// Échantillon « Resource History » (`/api/diagnostics/resources`).
public struct DiagResourceSample: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: Int64 { tMs }
    public let tMs: Int64
    public let cpu: Double
    public let rssKb: UInt64
    public let processes: Int
    enum CodingKeys: String, CodingKey {
        case tMs = "t_ms"
        case cpu
        case rssKb = "rss_kb"
        case processes
    }
}

public struct DiagResourceHistory: Codable, Sendable, Equatable {
    public let intervalSecs: Int
    public let windowSecs: Int
    public let samples: [DiagResourceSample]
    enum CodingKeys: String, CodingKey {
        case intervalSecs = "interval_secs"
        case windowSecs = "window_secs"
        case samples
    }
}

/// Lien « Create link » avec libellé et permissions (`/api/pair/scoped`).
public struct ScopedPairing: Codable, Sendable, Equatable {
    public let uri: String
    public let code: String
    public let label: String
    public let scopes: [String]
    public let fingerprint: String
}

@MainActor
public extension FondationStoreViewModel {
    private func extrasGet<T: Decodable>(_ path: String, _ query: [URLQueryItem] = []) async -> T? {
        var c = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { c?.queryItems = query }
        guard let url = c?.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func diagnosticsProcesses() async -> DiagProcessTree? {
        await extrasGet("api/diagnostics/processes")
    }

    func diagnosticsResources(windowSecs: Int) async -> DiagResourceHistory? {
        await extrasGet("api/diagnostics/resources", [URLQueryItem(name: "window_secs", value: String(windowSecs))])
    }

    /// Envoie SIGINT ou SIGKILL à un descendant du serveur. Renvoie le message d'erreur du serveur, ou nil si c'est fait.
    func diagnosticsSignal(pid: UInt32, signal: String) async -> String? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/diagnostics/processes/\(pid)/signal"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["signal": signal])
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return "Could not confirm signal" }
        return http.statusCode == 200 ? nil : (String(data: data, encoding: .utf8) ?? "Could not confirm signal")
    }

    func createScopedPairing(label: String, scopes: [String]) async -> ScopedPairing? {
        await extrasGet("api/pair/scoped", [URLQueryItem(name: "label", value: label), URLQueryItem(name: "scopes", value: scopes.joined(separator: ","))])
    }
}
