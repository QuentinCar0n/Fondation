import Foundation

public extension FondationStoreViewModel {
    /// `PUT /api/settings` qui dit s'il a réussi (`saveSettings` ne le dit pas).
    /// En cas de succès, `settings` prend la réponse du démon.
    func saveSettingsChecked(_ updated: ServerSettings) async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/settings"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = settingsBody(updated)
        guard let (d, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return false }
        if let saved = try? JSONDecoder().decode(ServerSettings.self, from: d) { keepHostSettings(saved) }
        return true
    }

    /// `GET /api/settings` qui dit s'il a réussi.
    @discardableResult
    func refreshSettingsChecked() async -> Bool {
        guard let (d, resp) = try? await session.data(from: baseURL.appendingPathComponent("api/settings")),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let s = try? JSONDecoder().decode(ServerSettings.self, from: d) else { return false }
        keepHostSettings(s)
        return true
    }

    internal func keepHostSettings(_ s: ServerSettings) {
        hostSettings[baseURL] = s
        settings = s
    }

    /// What this device changed since the host last sent its settings. The rest of this copy may be older than
    /// what another device saved meanwhile (#11).
    internal func settingsBody(_ updated: ServerSettings) -> Data? {
        updated.changes(since: hostSettings[baseURL])
    }
}

extension ServerSettings {
    /// The keys whose value is not the one of `base`, as JSON; every key without a base.
    func changes(since base: ServerSettings?) -> Data? {
        func object(_ s: ServerSettings) -> [String: Any]? {
            (try? JSONEncoder().encode(s)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        guard let new = object(self) else { return nil }
        let old = base.flatMap(object) ?? [:]
        return try? JSONSerialization.data(withJSONObject: new.filter { key, value in
            !((old[key] as? NSObject)?.isEqual(value) ?? false)
        })
    }
}
