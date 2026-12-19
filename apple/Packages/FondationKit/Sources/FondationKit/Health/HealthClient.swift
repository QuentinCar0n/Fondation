import Foundation

/// The daemon's Health routes (`crates/fondation-remote/src/health`).
public struct HealthClient: Sendable {
    public var baseURL: URL
    public init(baseURL: URL) { self.baseURL = baseURL }

    public struct Failure: Error, LocalizedError, Sendable {
        public var status: Int
        public var message: String
        public var errorDescription: String? { message }
    }

    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
                         timeout: TimeInterval = 20) async throws -> Data {
        var url = baseURL.appendingPathComponent(path)
        if !query.isEmpty, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.queryItems = query
            url = c.url ?? url
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        LocalDaemonAuth.shared.authorize(&req) // the daemon serves Health data only with its token
        let (data, resp) = try await DaemonClient.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let errors = (obj?["errors"] as? [String])?.joined(separator: "\n")
            throw Failure(status: code, message: errors ?? obj?["error"] as? String ?? "HTTP \(code)")
        }
        return data
    }

    public func state() async throws -> HealthSnapshot {
        try JSONDecoder().decode(HealthSnapshot.self, from: try await request("api/health-data"))
    }

    public func setEnabled(_ on: Bool, access: [HealthMetric: Bool]? = nil) async throws -> HealthSnapshot {
        var body: [String: Any] = ["enabled": on]
        if let access { body["access"] = Dictionary(uniqueKeysWithValues: access.map { ($0.key.rawValue, $0.value) }) }
        return try await settings(body)
    }

    public func setAccess(_ metric: HealthMetric, _ allowed: Bool) async throws -> HealthSnapshot {
        try await settings(["access": [metric.rawValue: allowed]])
    }

    private func settings(_ body: [String: Any]) async throws -> HealthSnapshot {
        let data = try JSONSerialization.data(withJSONObject: body)
        return try JSONDecoder().decode(HealthSnapshot.self, from: try await request("api/health-data/settings", method: "PUT", body: data))
    }

    /// Sends daily summaries (sleep in minutes). Returns how many days the daemon took.
    @discardableResult
    public func sync(device: String, days: [HealthMetric: [HealthDaySummary]]) async throws -> Int {
        struct Body: Encodable { var device: String; var days: [String: [HealthDaySummary]] }
        let body = Body(device: device, days: Dictionary(uniqueKeysWithValues: days.map { ($0.key.rawValue, $0.value) }))
        let data = try await request("api/health-data/sync", method: "POST", body: try JSONEncoder().encode(body), timeout: 60)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["accepted"] as? Int ?? 0
    }

    public func deleteData() async throws -> HealthSnapshot {
        try JSONDecoder().decode(HealthSnapshot.self, from: try await request("api/health-data/data", method: "DELETE"))
    }

    /// The text attached to a chat started from Health (allowed categories only; logged as a read).
    public func context(range: HealthRange, metric: HealthMetric? = nil) async throws -> String {
        var q = [URLQueryItem(name: "range", value: range.wire)]
        if let metric { q.append(URLQueryItem(name: "category", value: metric.rawValue)) }
        let data = try await request("api/health-data/context", query: q)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["text"] as? String ?? ""
    }
}
