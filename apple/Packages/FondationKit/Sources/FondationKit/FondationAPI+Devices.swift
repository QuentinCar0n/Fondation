import Foundation

// Appareils (simulateurs) : découverte, boot/shutdown, captures, détail, événements et actions.

extension FondationStoreViewModel {
    /// Routes Device : `FONDATION_DEVICES_URL` permet de viser un autre démon (tests avec un faux simctl).
    private var devicesBaseURL: URL {
        ProcessInfo.processInfo.environment["FONDATION_DEVICES_URL"].flatMap(URL.init(string:)) ?? baseURL
    }

    public func refreshDevices() async {
        let url = devicesBaseURL.appendingPathComponent("api/devices/discovery")
        if let (d, _) = try? await session.data(from: url),
           let r = try? JSONDecoder().decode(DeviceDiscovery.self, from: d) {
            devices = r.devices
            deviceDiscoveryWarning = r.warning
            deviceDiscoveryFailed = false
        } else if let (d, _) = try? await session.data(from: devicesBaseURL.appendingPathComponent("api/devices")),
                  let list = try? JSONDecoder().decode([DeviceInfo].self, from: d) {
            devices = list
            deviceDiscoveryWarning = nil
            deviceDiscoveryFailed = false
        } else {
            // Keep the last list: a dropped request must not empty a panel the user is watching.
            deviceDiscoveryFailed = true
        }
        deviceDiscoveryDone = true
    }

    /// Hosts of Settings > Devices with their devices or why they are unreachable
    /// (`GET /api/devices/hosts`, cached by the daemon; `force` asks it to probe again).
    public func refreshDeviceHosts(force: Bool = false) async {
        var url = devicesBaseURL.appendingPathComponent("api/devices/hosts")
        if force { url.append(queryItems: [URLQueryItem(name: "refresh", value: "1")]) }
        guard let (d, resp) = try? await session.data(from: url), (resp as? HTTPURLResponse)?.statusCode == 200,
              let r = try? JSONDecoder().decode(DeviceHostList.self, from: d) else { return }
        if r.hosts != deviceHosts { deviceHosts = r.hosts }
    }

    /// Démarre l'appareil ; renvoie le message d'erreur simctl éventuel.
    @discardableResult
    public func bootDevice(_ id: String) async -> String? {
        let r = await devicePOST("api/devices/\(id)/boot", body: [:])
        await refreshDevices()
        return r
    }

    @discardableResult
    public func shutdownDevice(_ id: String) async -> String? {
        let r = await devicePOST("api/devices/\(id)/shutdown", body: [:])
        if openDeviceId == id { openDeviceId = nil }
        if floatingDeviceId == id { floatingDeviceId = nil }
        await refreshDevices()
        return r
    }

    public func fetchDeviceScreenshot(_ id: String) async -> Data? {
        if let (d, resp) = try? await session.data(from: devicesBaseURL.appendingPathComponent("api/devices/\(id)/screenshot")),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            return d
        }
        return nil
    }

    /// État lu de l'appareil (Appearance, Text size, toggles, app au premier plan).
    public func refreshDeviceDetail(_ id: String) async {
        if let (d, _) = try? await session.data(from: devicesBaseURL.appendingPathComponent("api/devices/\(id)/detail")),
           let detail = try? JSONDecoder().decode(DeviceDetail.self, from: d) {
            deviceDetails[id] = detail
        }
    }

    public func refreshDeviceEvents(_ id: String) async {
        if let (d, _) = try? await session.data(from: devicesBaseURL.appendingPathComponent("api/devices/\(id)/events")),
           let list = try? JSONDecoder().decode([DeviceEvent].self, from: d) {
            deviceEvents[id] = list
        }
    }

    /// Action T3 `controls.act({type, ...})` traduite en simctl par le démon. Renvoie l'erreur éventuelle.
    @discardableResult
    public func deviceAction(_ id: String, _ action: [String: Any]) async -> String? {
        let r = await devicePOST("api/devices/\(id)/action", body: action)
        await refreshDeviceDetail(id)
        await refreshDeviceEvents(id)
        return r
    }

    /// "Save screenshot" : PNG dans ~/Downloads (macOS) ou Documents (iOS), nommé comme T3.
    public func saveDeviceScreenshot(_ id: String, name: String) async -> URL? {
        guard let png = await fetchDeviceScreenshot(id) else { return nil }
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("\(safe)-\(ms).png")
        do { try png.write(to: url) } catch { return nil }
        return url
    }

    private func devicePOST(_ path: String, body: [String: Any]) async -> String? {
        var req = URLRequest(url: devicesBaseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else {
            return "The device host is unreachable."
        }
        if (200..<300).contains(http.statusCode) { return nil }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let e = obj["error"] as? String {
            return e
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Device action failed (\(http.statusCode))." : text
    }
}
