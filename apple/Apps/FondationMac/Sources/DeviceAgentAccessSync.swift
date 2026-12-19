import FondationKit
import SwiftUI

/// Settings > Devices > "Agents can use devices": the daemon decides with its KV key
/// `devices.agent_access` (absent or true: new agent sessions get the device tools; false: refused).
/// The switch shows the daemon's value when the page opens and writes each change back to it.
struct DeviceAgentAccessSync: ViewModifier {
    static let kvKey = "devices.agent_access"
    let store: FondationStoreViewModel
    @AppStorage(Pref.agentDeviceAccess) private var on = true
    /// The daemon's value as last read or written; nil until the first read answers.
    @State private var synced: Bool?

    func body(content: Content) -> some View {
        content
            .task(id: store.baseURL) {
                synced = nil
                if case .some(let value) = await MacKV.read(store, Self.kvKey, as: Bool.self) {
                    synced = value ?? true
                    on = value ?? true
                } else {
                    synced = on // daemon unreachable: keep the switch, later changes still go to it
                }
            }
            .onChange(of: on) { _, v in
                guard synced != nil, v != synced else { return }
                synced = v
                MacKV.write(store, Self.kvKey, v)
            }
    }
}
