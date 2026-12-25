import FondationKit
import SwiftUI

// Wave 4A, Devices > Device hosts :
// - hôte Simlock : passerelle, jeton d'agent, limites de baux (« Up to N devices at once… ») ;
// - hôte Expo : jeton, vérification du compte, « Expo project », limites de sessions.
// Rangés dans le KV `deviceHosts` de l'environnement (le jeton reste sur ce serveur).

struct DeviceHostW4: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var kind: String
    var label = ""
    // Simlock
    var origin = ""
    var agentToken = ""
    var maxLeases = 2
    var maxLeaseMinutes = 60
    // Expo
    var expoToken = ""
    /// nil : « From the thread's project » (extra.eas.projectId de la config de l'app).
    var appId: String?
    var maxConcurrentSessions = 2
    var maxSessionMinutes = 60
    var idleMinutes = 10
    var enabled = true

    static let kvKey = "deviceHosts"

    var summary: String {
        if kind == "expo" {
            let sessions = maxConcurrentSessions == 1 ? "1 session" : "\(maxConcurrentSessions) sessions"
            return "Up to \(sessions) at once, each stopped after \(maxSessionMinutes) min or \(idleMinutes) idle min"
        }
        if maxLeases == 1 { return "Up to 1 device at once, each released after \(maxLeaseMinutes) min" }
        return "Up to \(maxLeases) devices at once, each released after \(maxLeaseMinutes) min"
    }
}

struct DeviceHostsSection: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @AppStorage(Pref.simlock) private var simlockLab = false
    @State private var hosts: [DeviceHostW4] = []
    @State private var editing: DeviceHostW4?
    @State private var removing: DeviceHostW4?

    private var envName: String { store.shell?.environment.name ?? "This Mac" }

    var body: some View {
        SSection("Device hosts", accessory: {
            Menu {
                Button("Add Simlock host") { editing = DeviceHostW4(kind: "simlock") }
                    .disabled(!simlockLab)
                Button("Add Expo host") { editing = DeviceHostW4(kind: "expo") }
            } label: {
                SDropdownLabel(text: "Add host", width: 120, icon: "plus")
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Add device host")
            .help(simlockLab ? "" : "Turn on Simlock device hosts in Labs to add a Simlock host.")
        }) {
            if hosts.isEmpty {
                SRow("No device hosts", "Lease simulators from a Simlock gateway or start Expo sessions from \(envName).")
            }
            ForEach(hosts) { h in
                SRow(h.label.isEmpty ? (h.kind == "expo" ? "Expo" : h.origin) : h.label,
                     (h.kind == "expo" ? "Expo · " : "Simlock · ") + h.summary) {
                    HStack(spacing: 6) {
                        SSwitch(isOn: Binding(get: { h.enabled }, set: { on in
                            if let i = hosts.firstIndex(where: { $0.id == h.id }) { hosts[i].enabled = on; save() }
                        }), label: "Use \(h.label)")
                        SIconButton(icon: "pencil", label: "Edit \(h.label)") { editing = h }
                        SIconButton(icon: "trash-2", label: "Remove \(h.label)") { removing = h }
                    }
                }
            }
        }
        .task {
            hosts = MacKV.cached(store, DeviceHostW4.kvKey, as: [DeviceHostW4].self) ?? []
            if let r = await MacKV.read(store, DeviceHostW4.kvKey, as: [DeviceHostW4].self) { hosts = r ?? [] }
        }
        .sheet(item: $editing) { h in
            Group {
                if h.kind == "expo" {
                    ExpoHostSheet(host: h, isNew: !hosts.contains { $0.id == h.id }, environmentName: envName, onSave: upsert) { editing = nil }
                } else {
                    SimlockHostSheet(host: h, isNew: !hosts.contains { $0.id == h.id }, environmentName: envName, onSave: upsert) { editing = nil }
                }
            }
        }
        .confirmationDialog("Remove \(removing?.label ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let r = removing { hosts.removeAll { $0.id == r.id }; save() }
                removing = nil
            }
        } message: { Text("Its token is deleted from this environment.") }
    }

    private func upsert(_ h: DeviceHostW4) {
        if let i = hosts.firstIndex(where: { $0.id == h.id }) { hosts[i] = h } else { hosts.append(h) }
        save()
        editing = nil
    }

    private func save() { MacKV.write(store, DeviceHostW4.kvKey, hosts) }
}

/// Champ numérique borné.
private struct HostLimitField: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).settingsFont(12, .medium)
            HStack(spacing: 4) {
                TextField("", value: $value, format: .number).textFieldStyle(.roundedBorder).frame(width: 64)
                    .accessibilityLabel(title)
                Text("\(range.lowerBound)–\(range.upperBound)").settingsFont(11).foregroundStyle(.secondary)
            }
        }
    }
}

// ── Simlock ──

struct SimlockHostSheet: View {
    @Environment(\.colorScheme) private var scheme
    @State var host: DeviceHostW4
    let isNew: Bool
    let environmentName: String
    let onSave: (DeviceHostW4) -> Void
    let onClose: () -> Void
    @State private var tokenDraft = ""
    @State private var tokenCleared = false
    @State private var error: String?

    private var hasSavedToken: Bool { !host.agentToken.isEmpty && !tokenCleared }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "Add Simlock host" : "Edit Simlock host").settingsFont(15, .semibold).foregroundStyle(SettingsColors.strong(scheme))
            SNote("Each selected environment's server leases devices from your Simlock gateway with its own agent token, and releases them when they close.")
            SMuted("Connect from \(environmentName).")
            field("Label") { STextField(placeholder: "Office Mac mini", text: $host.label, width: nil) }
            field("Gateway origin") { STextField(placeholder: "https://gateway.example.ts.net:4700", text: $host.origin, width: nil, mono: true) }
            field("Agent token") {
                HStack(spacing: 6) {
                    SecureField(hasSavedToken ? "Saved. Enter a new token to replace it." : "Agent token", text: $tokenDraft)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("Agent token")
                    if hasSavedToken {
                        SIconButton(icon: "x", label: "Clear agent token") { tokenCleared = true; tokenDraft = "" }
                    }
                }
            }
            HStack(spacing: 16) {
                HostLimitField(title: "Devices at once", value: $host.maxLeases, range: 1...20)
                HostLimitField(title: "Lease minutes", value: $host.maxLeaseMinutes, range: 5...480)
            }
            SMuted(host.summary)
            if let error { Text(error).settingsFont(12).foregroundStyle(FStyle.removed) }
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton(isNew ? "Add host" : "Save", prominent: true) { save() }
            }
        }
        .padding(20).frame(width: 460)
        .pageInfoHost("Simlock host")
    }

    private func field<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(title).settingsFont(12, .medium); c() }
    }

    /// Mêmes contrôles que : libellé, origine http(s) sans chemin, limites dans les plages.
    private func save() {
        var h = host
        h.label = h.label.trimmingCharacters(in: .whitespaces)
        h.origin = h.origin.trimmingCharacters(in: .whitespaces)
        guard !h.label.isEmpty else { error = "Give the host a label."; return }
        let u = URL(string: h.origin)
        guard let u, ["http", "https"].contains(u.scheme ?? ""), u.host != nil, u.path.isEmpty || u.path == "/" else {
            error = "Enter the gateway's origin, such as https://gateway.example.ts.net:4700."
            return
        }
        guard (1...20).contains(h.maxLeases), (5...480).contains(h.maxLeaseMinutes) else {
            error = "Keep the limits within the ranges shown."
            return
        }
        if tokenCleared { h.agentToken = "" }
        if !tokenDraft.isEmpty { h.agentToken = tokenDraft }
        onSave(h)
    }
}

// ── Expo ──

struct ExpoHostSheet: View {
    @Environment(\.colorScheme) private var scheme
    @State var host: DeviceHostW4
    let isNew: Bool
    let environmentName: String
    let onSave: (DeviceHostW4) -> Void
    let onClose: () -> Void

    enum Account: Equatable { case idle, checking, signedIn(String, source: String), failed(String) }
    @State private var tokenDraft = ""
    @State private var account: Account = .idle
    @State private var apps: [(id: String, name: String)] = []
    @State private var error: String?

    private static let threadProject = "thread-project"
    private var token: String { tokenDraft.isEmpty ? host.expoToken : tokenDraft }
    private var signedIn: Bool { if case .signedIn = account { return true } else { return false } }

    private var accountText: String {
        switch account {
        case .signedIn(let name, let source):
            switch source {
            case "settings": return "Signed in as \(name) with the access token saved here."
            case "env": return "Signed in as \(name) with EXPO_TOKEN on \(environmentName)."
            default: return "Signed in as \(name) with eas login on \(environmentName)."
            }
        case .failed(let e): return e
        case .checking: return "Checking the Expo account…"
        case .idle: return "Check the Expo account before choosing a project."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "Add Expo host" : "Edit Expo host").settingsFont(15, .semibold).foregroundStyle(SettingsColors.strong(scheme))
            SNote("The environment's server signs in to Expo and starts the sessions. Without a token here it uses EXPO_TOKEN, then its eas login.")
            field("Label") { STextField(placeholder: "Expo", text: $host.label, width: nil) }
            field("Access token") {
                HStack(spacing: 6) {
                    SecureField(host.expoToken.isEmpty ? "Optional" : "Saved. Enter a new token to replace it.", text: $tokenDraft)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("Expo access token")
                    SButton("Check account") { Task { await check() } }.disabled(account == .checking)
                }
            }
            Text(accountText).settingsFont(12)
                .foregroundStyle({ if case .failed = account { return FStyle.removed } else { return SettingsColors.muted(scheme) } }())
                .fixedSize(horizontal: false, vertical: true)
            field("Expo project") {
                SPicker(value: Binding(get: { host.appId ?? Self.threadProject }, set: { host.appId = $0 == Self.threadProject ? nil : $0 }),
                        options: [(Self.threadProject, "From the chat's project")] + apps.map { ($0.id, $0.name) },
                        width: 300, label: "Expo project")
                    .disabled(!signedIn)
            }
            SNote("Expo project", "Sessions bill the project's Expo account. \"From the chat's project\" reads extra.eas.projectId from the project's app config.")
            HStack(spacing: 16) {
                HostLimitField(title: "Sessions at once", value: $host.maxConcurrentSessions, range: 1...20)
                HostLimitField(title: "Session minutes", value: $host.maxSessionMinutes, range: 5...115)
                HostLimitField(title: "Idle minutes", value: $host.idleMinutes, range: 1...60)
            }
            SMuted(host.summary)
            if let error { Text(error).settingsFont(12).foregroundStyle(FStyle.removed) }
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton(isNew ? "Add host" : "Save", prominent: true) { save() }
            }
        }
        .padding(20).frame(width: 500)
        .pageInfoHost("Expo host")
    }

    private func field<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(title).settingsFont(12, .medium); c() }
    }

    private func save() {
        var h = host
        h.label = h.label.trimmingCharacters(in: .whitespaces)
        if h.label.isEmpty { h.label = "Expo" }
        guard (1...20).contains(h.maxConcurrentSessions), (5...115).contains(h.maxSessionMinutes), (1...60).contains(h.idleMinutes) else {
            error = "Keep the limits within the ranges shown."
            return
        }
        if !tokenDraft.isEmpty { h.expoToken = tokenDraft }
        onSave(h)
    }

    /// Avec un jeton : API GraphQL d'Expo (compte et apps). Sans jeton : `eas whoami` sur ce Mac.
    private func check() async {
        account = .checking
        if token.isEmpty {
            let r = await SettingsShell.capture("if [ -n \"$EXPO_TOKEN\" ]; then echo src=env; fi; eas whoami 2>&1")
            let lines = r.output.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
            let src = lines.contains("src=env") ? "env" : "login"
            if r.status == 0, let name = lines.last(where: { $0 != "src=env" && !$0.isEmpty }) {
                account = .signedIn(name, source: src)
            } else {
                account = .failed(lines.last ?? "eas whoami failed.")
            }
            return
        }
        let full = "{ meActor { __typename ... on User { username } ... on Robot { firstName } accounts { name apps(offset: 0, limit: 50) { id fullName } } } }"
        let basic = "{ meActor { __typename ... on User { username } ... on Robot { firstName } } }"
        var result = await Self.graphQL(token, full)
        if result == nil || result?["data"] == nil { result = await Self.graphQL(token, basic) }
        guard let obj = result, let data = obj["data"] as? [String: Any], let me = data["meActor"] as? [String: Any] else {
            let msg = ((result?["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "Expo did not accept this token."
            account = .failed(msg)
            return
        }
        let name = me["username"] as? String ?? me["firstName"] as? String ?? "Expo"
        apps = ((me["accounts"] as? [[String: Any]]) ?? []).flatMap { acc in
            ((acc["apps"] as? [[String: Any]]) ?? []).compactMap { a in
                (a["id"] as? String).map { ($0, a["fullName"] as? String ?? $0) }
            }
        }
        account = .signedIn(name, source: "settings")
    }

    private static func graphQL(_ token: String, _ query: String) async -> [String: Any]? {
        var req = URLRequest(url: URL(string: "https://api.expo.dev/graphql")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])
        guard let (d, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }
}
