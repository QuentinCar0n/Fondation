import FondationKit
import SwiftUI

/// Settings > Devices > "Device sources" (`ssh://` hosts) live in this Mac's preferences, but the
/// daemon lists their simulators (`GET /api/devices/hosts`, device_hosts.rs). This modifier copies
/// them, with each source's identity file, to the daemon's KV key `devices.sources` as
/// `[{source, identity}]` whenever they change, and once per daemon.
struct DeviceSourcesSync: ViewModifier {
    static let kvKey = "devices.sources"
    let store: FondationStoreViewModel
    @AppStorage(Pref.deviceSources) private var sourcesJSON = ""
    /// Last payload sent to this daemon, so an unrelated preference change sends nothing.
    @State private var sent: Data?

    struct Entry: Codable, Equatable {
        let source: String
        let identity: String?
    }

    /// Pure: the sources of the preference, each with its identity file (empty means none).
    static func entries(sourcesJSON: String, identity: (String) -> String) -> [Entry] {
        let sources = PrefJSON.decode(sourcesJSON, as: [String].self) ?? []
        return sources.map { s in
            let i = identity(s).trimmingCharacters(in: .whitespaces)
            return Entry(source: s, identity: i.isEmpty ? nil : i)
        }
    }

    func body(content: Content) -> some View {
        content
            .task(id: store.baseURL) { sent = nil; push() }
            .onChange(of: sourcesJSON) { _, _ in push() }
            // The identity file is a per-source preference (SSHDeviceSourceCheck).
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in push() }
    }

    private func push() {
        // Never configured on this Mac: leave the daemon's list alone (another Mac may have set it).
        guard !sourcesJSON.isEmpty else { return }
        let list = Self.entries(sourcesJSON: sourcesJSON) {
            UserDefaults.standard.string(forKey: "pref.devices.identity.\($0)") ?? ""
        }
        guard let data = try? JSONEncoder().encode(list), data != sent else { return }
        sent = data
        MacKV.write(store, Self.kvKey, data)
    }
}
