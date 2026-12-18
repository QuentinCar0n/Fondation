import FondationKit
import SwiftUI

// Settings > Sharing & access: devices paired through a link (security gap A4). Each one holds
// its own token with the link's permissions; Revoke cuts it off at once (its next request is
// refused, its open connections close) and it must pair again.

struct PairedClientsSettingsSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var clients: [PairedClient]?
    @State private var loadFailed = false
    @State private var revokeFailed = false

    var body: some View {
        SSection("Paired devices", subtitle: "Devices that joined with a pairing link. Each one only has the permissions of its link.", accessory: {
            SSmallButton("Refresh", icon: "refresh-cw") { Task { await load() } }
        }) {
            if let clients, !clients.isEmpty {
                ForEach(clients) { c in
                    SRow(c.label, detail(c)) {
                        SConfirmSmall(title: "Revoke", confirmTitle: "Revoke \(c.label)?",
                                      message: "This device loses access at once and must pair again.", confirmLabel: "Revoke") {
                            Task {
                                if await store.revokePairedClient(c.id) { await load() } else { revokeFailed = true }
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("fd.settings.pairedClient.\(c.id)")
                }
            } else {
                SRow(clients == nil ? (loadFailed ? "Could not load paired devices" : "Loading paired devices") : "No paired devices",
                     clients == nil ? "" : "Create a link above, then open it on the device.") { EmptyView() }
            }
        }
        .task(id: store.baseURL) { await load() }
        .alert("Could not revoke this device", isPresented: $revokeFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The Mac did not confirm the change. Try again.")
        }
    }

    private func detail(_ c: PairedClient) -> String {
        let used = c.lastUsedMs.map { "last used " + Self.relative.localizedString(for: Date(timeIntervalSince1970: Double($0) / 1000), relativeTo: Date()) } ?? "not used yet"
        return "\(c.accessSummary) · \(used)"
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    private func load() async {
        let list = await store.fetchPairedClients()
        loadFailed = list == nil
        if let list { clients = list.sorted { $0.createdAtMs > $1.createdAtMs } }
    }
}
