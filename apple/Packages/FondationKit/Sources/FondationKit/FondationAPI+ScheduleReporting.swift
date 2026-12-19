import Foundation

// [ios-parity2] T3 SettingsScheduledTasksRouteScreen : « Could not run task », « Could not update task »,
// « Could not delete task » et « Last run failed: … ». nil = succès, sinon un message lisible.
extension FondationStoreViewModel {
    private func scheduleCall(_ path: String, method: String, body: Data? = nil) async -> String? {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 15
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (data, resp) = try? await session.data(for: req) else { return "Check the connection and try again." }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let t = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? "The request failed (\(code))." : t
        }
        return nil
    }

    public func runScheduleReporting(_ id: String) async -> String? {
        let r = await scheduleCall("api/schedules/\(id)/run", method: "POST", body: Data("{}".utf8))
        await refreshShell()
        await refreshAdminData()
        return r
    }

    public func setScheduleEnabledReporting(_ task: ScheduledTask, enabled: Bool) async -> String? {
        var t = task
        t.enabled = enabled
        let r = await scheduleCall("api/schedules", method: "POST", body: try? JSONEncoder().encode(t))
        await refreshAdminData()
        return r
    }

    public func deleteScheduleReporting(_ id: String) async -> String? {
        let r = await scheduleCall("api/schedules/\(id)", method: "DELETE")
        await refreshAdminData()
        return r
    }

    /// Erreur du dernier lancement (kv `schedule.<id>.last_error`), nil après un lancement réussi.
    public func scheduleLastError(_ id: String) async -> String? {
        guard let d = await fetchKV("schedule.\(id).last_error") else { return nil }
        if let s = try? JSONDecoder().decode(String.self, from: d) { return s.isEmpty ? nil : s }
        if let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let s = o["value"] as? String { return s.isEmpty ? nil : s }
        return nil
    }
}
