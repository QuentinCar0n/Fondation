import Foundation

public extension FondationStoreViewModel {
    /// `PUT /api/settings` qui dit s'il a réussi (`saveSettings` ne le dit pas).
    /// En cas de succès, `settings` prend la réponse du démon.
    func saveSettingsChecked(_ updated: ServerSettings) async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/settings"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(updated)
        guard let (d, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return false }
        if let saved = try? JSONDecoder().decode(ServerSettings.self, from: d) { settings = saved }
        return true
    }

    /// `GET /api/settings` qui dit s'il a réussi.
    @discardableResult
    func refreshSettingsChecked() async -> Bool {
        guard let (d, resp) = try? await session.data(from: baseURL.appendingPathComponent("api/settings")),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let s = try? JSONDecoder().decode(ServerSettings.self, from: d) else { return false }
        settings = s
        return true
    }
}
