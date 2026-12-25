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

    /// `settings_updated`: another device, an agent or this app saved the settings (#11). What this device
    /// changed and has not saved yet stays.
    internal func applySettingsEvent(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let new = try? JSONDecoder().decode(ServerSettings.self, from: data) else { return }
        let mine = settings.flatMap { s in hostSettings[baseURL].flatMap { s.changes(since: $0) } }
        hostSettings[baseURL] = new
        let shown = mine.flatMap { new.applying($0) } ?? new
        if settings != shown { settings = shown }
    }

    /// What this device changed since the host last sent its settings. The rest of this copy may be older than
    /// what another device saved meanwhile (#11).
    internal func settingsBody(_ updated: ServerSettings) -> Data? {
        updated.changes(since: hostSettings[baseURL])
    }
}

extension ServerSettings {
    /// These settings with the values of `changes(since:)` over them.
    func applying(_ changes: Data) -> ServerSettings? {
        guard let own = try? JSONEncoder().encode(self),
              let base = try? JSONSerialization.jsonObject(with: own) as? [String: Any],
              let over = try? JSONSerialization.jsonObject(with: changes) as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: base.merging(over) { $1 }) else { return nil }
        return try? JSONDecoder().decode(ServerSettings.self, from: data)
    }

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
