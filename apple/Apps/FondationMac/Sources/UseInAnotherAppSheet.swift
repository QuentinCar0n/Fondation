import AppKit
import SwiftUI
import FondationKit

// T3 UseInAnotherAppDialog : « Use Fondation in another app (MCP) », assistant en trois étapes
// App, Access, Connect. Les apps de cette machine reçoivent l'URL MCP locale du démon ; « Something
// else… » donne l'URL, les étapes et un code d'appairage à usage unique (`/api/pair/scoped`).

struct UseInAnotherAppSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let onClose: () -> Void
    var onManageAccess: () -> Void = {}

    struct McpApp: Identifiable, Equatable {
        let id: String
        let name: String
        let bundleId: String?
        /// Commande à lancer là où l'app tourne, sinon nil (configuration JSON ou lien).
        let command: ((String) -> String)?
        static func == (a: McpApp, b: McpApp) -> Bool { a.id == b.id }
    }

    static let apps: [McpApp] = [
        McpApp(id: "claude-code", name: "Claude Code", bundleId: nil, command: { "claude mcp add --transport http fondation \($0)" }),
        McpApp(id: "codex", name: "Codex", bundleId: nil, command: { "codex mcp add fondation --url \($0)" }),
        McpApp(id: "claude", name: "Claude", bundleId: "com.anthropic.claudefordesktop", command: nil),
        McpApp(id: "cursor", name: "Cursor", bundleId: "com.todesktop.230313mzl4w4u92", command: nil),
    ]

    @State private var step = 0
    @State private var choice: McpApp?
    @State private var other = false
    @State private var access = "auto"
    @State private var code: (value: String, expires: Date)?
    @State private var pending = false
    @State private var codeError: String?
    @State private var now = Date()
    @State private var copied: String?

    private var envName: String { store.shell?.environment.name ?? "This Mac" }
    private var mcpURL: String { store.baseURL.appendingPathComponent("mcp").absoluteString }
    private var appName: String? { other ? nil : choice?.name }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Use Fondation in another app (MCP) · \(envName)").font(.system(size: 16, weight: .semibold)).lineLimit(1)
                Spacer()
            }
            if !store.isConnected {
                Text("Connect to an environment first.").font(SFont.ui(14, .medium))
                footer(done: true)
            } else {
                steps
                Group {
                    switch step {
                    case 0: appStep
                    case 1: accessStep
                    default: connectStep
                    }
                }
                .frame(minHeight: 220, alignment: .top)
                footer(done: step == 2)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { await ManagedPolicyModel.shared.load(store.baseURL) }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now = $0 }
    }

    private var steps: some View {
        HStack(spacing: 6) {
            ForEach(Array(["App", "Access", "Connect"].enumerated()), id: \.offset) { i, t in
                Button { if i <= step { step = i } } label: {
                    Text("\(i + 1). \(t)").font(SFont.ui(12, i == step ? .semibold : .regular))
                        .foregroundStyle(i == step ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme))
                }
                .buttonStyle(.plain).disabled(i > step)
                if i < 2 { Rectangle().fill(SettingsColors.divider(scheme)).frame(width: 18, height: 1) }
            }
        }
    }

    // ── App ──

    private var appStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Which app?").font(SFont.ui(13, .medium))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(Self.apps) { app in
                    let on = choice == app && !other
                    Button { choice = app; other = false } label: {
                        VStack(spacing: 6) {
                            appIcon(app).frame(width: 36, height: 36)
                            Text(app.name).font(SFont.ui(12, .medium)).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(on ? T3.accent(scheme).opacity(0.1) : .clear))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(on ? T3.accent(scheme) : .clear, lineWidth: 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            Button { other = true; choice = nil } label: {
                Text("Something else…").font(SFont.ui(13, .medium)).frame(maxWidth: .infinity).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).strokeBorder(other ? T3.accent(scheme) : SettingsColors.cardBorder(scheme), lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private func appIcon(_ app: McpApp) -> some View {
        if let id = app.bundleId, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
        } else {
            Image(systemName: "terminal").font(.system(size: 18)).foregroundStyle(SettingsColors.muted(scheme))
                .frame(width: 36, height: 36).background(RoundedRectangle(cornerRadius: 8).fill(SettingsColors.strong(scheme).opacity(0.06)))
        }
    }

    // ── Access ──

    private func denial(_ level: String) -> String? {
        if let d = ManagedPolicyModel.shared.denial("remoteClients") { return d }
        if level != "read-only", ManagedPolicyModel.shared.runtimeDenial(level) != nil {
            return "This device cannot grant this on \(envName)."
        }
        return nil
    }

    private var accessStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(appName.map { "What can \($0) do?" } ?? "What can the app do?").font(SFont.ui(13, .medium))
            ForEach(MachineLinkAccess.levels, id: \.value) { l in
                let why = denial(l.value)
                Button { if why == nil { access = l.value } } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: access == l.value ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(access == l.value ? T3.accent(scheme) : SettingsColors.muted(scheme))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(l.label).font(SFont.ui(13, .medium))
                            if l.value == "full-access" { Text("Runs commands and edits files without asking").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)) }
                            if let why { Text(why).font(SFont.ui(11)).foregroundStyle(T3.removed) }
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(why != nil).opacity(why == nil ? 1 : 0.55)
            }
        }
        .onAppear {
            if denial(access) != nil, let ok = ["auto", "auto-accept-edits", "approval-required", "read-only"].first(where: { denial($0) == nil }) { access = ok }
        }
    }

    // ── Connect ──

    private var connectStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let app = choice, !other {
                if let cmd = app.command?(mcpURL) {
                    copyRow("Command", cmd)
                    Text("Run these where \(app.name) runs.").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                } else {
                    SButton("Open \(app.name)", prominent: true) { openApp(app) }
                }
                copyRow("URL", mcpURL)
                Button("Set up another way") { other = true }.buttonStyle(.link).font(SFont.ui(12))
            } else {
                copyRow("URL", mcpURL)
                VStack(alignment: .leading, spacing: 3) {
                    Text("1. Add a remote MCP server in the app's settings.")
                    Text("2. Paste the URL above.")
                    Text("3. Pair it with the code below if the app runs on another device.")
                }
                .font(SFont.ui(12))
                Text("Apps that require their own client ID cannot connect.").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                approvalCode
            }
        }
    }

    private var approvalCode: some View {
        let live = code.map { $0.expires > now } ?? false
        let left = code.map { max(0, Int($0.expires.timeIntervalSince(now))) } ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Code to approve ") + Text(MachineLinkAccess.label(access)).bold()
                Spacer()
                if !live {
                    SSmallButton(pending ? "Getting code…" : (code == nil ? "Get code" : "New code")) { Task { await mint() } }.disabled(pending)
                }
            }
            .font(SFont.ui(13))
            if let c = code {
                if live {
                    copyRow("Code", c.value)
                    Text("Expires \(left / 60):\(String(format: "%02d", left % 60)) · one use").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                } else {
                    Text("The code expired.").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                }
            }
            if let codeError { Text(codeError).font(SFont.ui(11)).foregroundStyle(T3.removed) }
        }
    }

    private static func scopes(_ access: String) -> String {
        switch access {
        case "read-only": return "read-only"
        case "approval-required", "auto-accept-edits": return "threads"
        case "auto": return "threads,files"
        default: return "all"
        }
    }

    private func mint() async {
        pending = true
        codeError = nil
        defer { pending = false }
        var comps = URLComponents(url: store.baseURL.appendingPathComponent("api/pair/scoped"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "label", value: appName ?? "MCP client"), URLQueryItem(name: "scopes", value: Self.scopes(access))]
        guard let url = comps?.url, let (data, resp) = try? await DaemonClient.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let c = obj["code"] as? String else {
            codeError = "Could not get a code from \(envName). Try again."
            return
        }
        // Le démon garde le code une heure et l'efface au premier usage (`/api/pair/redeem`).
        code = (c, Date().addingTimeInterval(3600))
    }

    private func copyRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            Text(value).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Spacer(minLength: 4)
            Button {
                SettingsShell.copy(value)
                copied = label
            } label: {
                Image(systemName: copied == label ? "checkmark" : "doc.on.doc").font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy \(label)")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(SettingsColors.strong(scheme).opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SettingsColors.cardBorder(scheme), lineWidth: 1))
    }

    private func openApp(_ app: McpApp) {
        // Claude et Cursor lisent un serveur MCP depuis leur configuration : on la copie, puis on ouvre l'app.
        let cfg = "{\n  \"mcpServers\": {\n    \"fondation\": { \"type\": \"http\", \"url\": \"\(mcpURL)\" }\n  }\n}"
        SettingsShell.copy(cfg)
        ToastCenter.shared.show(.success, "Copied the MCP configuration", description: "Paste it in \(app.name)'s MCP settings.")
        if let id = app.bundleId, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        } else {
            ToastCenter.shared.show(.error, "\(app.name) is not installed", description: "Use Set up another way.")
        }
    }

    private func footer(done: Bool) -> some View {
        HStack {
            if step == 2 {
                SButton("Manage access") { onManageAccess() }
            }
            Spacer()
            if step == 1 { SButton("Back") { step = 0 } }
            if done {
                SButton("Done", prominent: true) { onClose() }
            } else {
                SButton("Next", prominent: true) { step += 1 }
                    .disabled(step == 0 ? (choice == nil && !other) : denial(access) != nil)
            }
        }
    }
}
