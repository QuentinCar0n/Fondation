import SwiftUI
import FondationKit

/// T3 "remote-links" mode of the Open in… menu: when the app talks to a daemon on
/// another machine, local editors cannot open that machine's files and Fondation has
/// no SSH editor route, so the menu shows the T3 hint in place of the editor list.
enum EnvSSHRoute {
    /// Name of the remote environment, or nil when the daemon runs on this Mac.
    @MainActor static func remoteName(_ store: FondationStoreViewModel) -> String?? {
        let host = (store.baseURL.host ?? "localhost").lowercased()
        let local = ["localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0"]
        if local.contains(host) { return nil }
        return .some(store.shell?.environment.name)
    }

    static func hint(_ name: String?) -> String {
        if let name, !name.isEmpty { return "No SSH route to \(name)" }
        return "No SSH route to this machine"
    }
}

struct EnvSSHRouteHintRow: View {
    let environment: String?
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Text(EnvSSHRoute.hint(environment))
            .font(.system(size: 13))
            .foregroundStyle(T3.fgMuted(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .accessibilityLabel(EnvSSHRoute.hint(environment))
    }
}
