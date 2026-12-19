import SwiftUI
import FondationKit

/// Assistant « Add provider » de T3 (AddProviderInstanceDialog) :
/// 1. Choose an agent (drivers, More providers, ACP Registry, Enter manually) ;
/// 2. Display name, Instance ID, Accent color, Add instance (ou « Continue to sign-in ») ;
/// 3. Sign in to <agent> (Codex, Claude Code) : la commande de connexion du CLI, lancée dans Terminal.
struct AddProviderSheet: View {
    @Environment(\.colorScheme) private var scheme
    let builtIns: [ProviderInstanceConfig]
    let registry: [ProviderInstanceConfig]
    let existingIds: Set<String>
    let onAdd: (ProviderInstanceConfig, _ accentHex: String?) -> Void
    let onCancel: () -> Void
    var environmentName: String = "this Mac"
    var registryLoading: Bool = false

    @State private var step = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "addprovider-signin" ? 3 : 1
    @State private var added: ProviderInstanceConfig?
    @State private var startedSignIn = false
    @State private var picked: ProviderInstanceConfig?
    @State private var moreProviders = false
    @State private var manual = false
    @State private var search = ""
    @State private var command = ""
    @State private var name = ""
    @State private var instanceId = ""
    @State private var useAccent = false
    @State private var accent = Color(T3.hex(0x5D63E6))

    private var filteredRegistry: [ProviderInstanceConfig] {
        let q = search.lowercased()
        return registry.filter { q.isEmpty || $0.label.lowercased().contains(q) || $0.driverKind.lowercased().contains(q) }
    }

    private var idValid: Bool {
        !instanceId.isEmpty && instanceId.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } && !existingIds.contains(instanceId)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add provider").font(.system(size: 16, weight: .semibold))
            stepIndicator
            switch step {
            case 1: chooseStep
            case 2: detailsStep
            default: signInStep
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    /// Étapes T3 de l'assistant : Provider, Identity, puis Sign in quand l'agent en demande un.
    private var stepNames: [String] { needsSignIn ? ["Provider", "Identity", "Sign in"] : ["Provider", "Identity"] }

    private var stepIndicator: some View {
        HStack(spacing: 6) {
            ForEach(Array(stepNames.enumerated()), id: \.offset) { i, n in
                if i > 0 { LucideIcon(name: "chevron-right", size: 11).foregroundStyle(SettingsColors.muted(scheme)) }
                Text(n).font(SFont.ui(12, i + 1 == step ? .semibold : .regular))
                    .foregroundStyle(i + 1 == step ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(step) of \(stepNames.count): \(stepNames[min(step, stepNames.count) - 1])")
    }

    private var chooseStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose an agent").font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            ForEach(builtIns) { r in driverRadio(r) }
            Toggle("More providers", isOn: $moreProviders).toggleStyle(.checkbox).font(SFont.ui(13))
            if moreProviders {
                Text("Or choose from ACP Registry").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                STextField(placeholder: "Search ACP Registry", text: $search, width: nil)
                    .accessibilityLabel("Search ACP Registry")
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if registryLoading {
                            Text("Searching the ACP Registry.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        } else if filteredRegistry.isEmpty {
                            Text("No compatible agents found").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        }
                        ForEach(filteredRegistry) { r in driverRadio(r) }
                    }
                }
                .frame(maxHeight: 160)
                Toggle("Enter manually", isOn: $manual).toggleStyle(.checkbox).font(SFont.ui(13))
                if manual {
                    // T3 AddProviderInstanceDialog : option « Local ACP ».
                    Text("Local ACP").font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    Text("Run an installed ACP executable on \(environmentName).").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    STextField(placeholder: "Local ACP command", text: $command, width: nil, mono: true)
                        .accessibilityLabel("Local ACP command")
                    if command.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("Executable is required.").font(SFont.ui(12)).foregroundStyle(T3.removed)
                    }
                }
            }
            HStack {
                Spacer()
                SButton("Cancel") { onCancel() }
                SButton("Next", prominent: true) {
                    if manual, !command.isEmpty {
                        let parts = command.split(separator: " ").map(String.init)
                        picked = ProviderInstanceConfig(instanceId: "acp-custom", label: parts.first ?? "ACP", driverKind: "acp", binaryPath: parts.first, args: Array(parts.dropFirst()), defaultModel: nil, enabled: true)
                    }
                    guard let p = picked else { return }
                    name = p.label
                    instanceId = uniqueId(p.driverKind)
                    step = 2
                }
                .disabled(picked == nil && (command.isEmpty || !manual))
            }
        }
    }

    private func driverRadio(_ r: ProviderInstanceConfig) -> some View {
        let sel = picked?.instanceId == r.instanceId && !manual
        return Button {
            picked = r
            manual = false
            AcpSupportCache.shared.probe(r)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: sel ? "largecircle.fill.circle" : "circle").foregroundStyle(sel ? SettingsColors.switchOn : SettingsColors.muted(scheme))
                AgentLogo(id: r.driverKind == "acp" ? (r.binaryPath ?? r.instanceId) : r.driverKind, label: r.label, size: 16)
                Text(r.label).font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                // Registre ACP : niveau de support d'après la réponse de l'agent à `initialize`.
                if r.driverKind == "acp" { AcpSupportBadge(instanceId: r.instanceId) }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(r.label)
        .accessibilityAddTraits(sel ? [.isButton, .isSelected] : .isButton)
    }

    private var detailsStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            field("Display name", "Shown in the provider list and model picker.") {
                STextField(placeholder: "e.g. Work", text: $name, width: 280).accessibilityLabel("Display name")
            }
            field("Instance ID", "Letters, digits, '-', or '_'.") {
                STextField(placeholder: "codex_work", text: $instanceId, width: 280, mono: true).accessibilityLabel("Instance ID")
            }
            field("Accent color", "Optional marker shown in the picker.") {
                HStack {
                    Toggle("Accent color", isOn: $useAccent).toggleStyle(.checkbox).labelsHidden()
                    ColorPicker("Accent color", selection: $accent, supportsOpacity: false).labelsHidden().disabled(!useAccent)
                        .accessibilityLabel("Accent color hue")
                }
            }
            if !needsSignIn {
                Text("This driver has no required configuration. You can add the instance now.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            }
            HStack {
                SButton("Back") { step = 1 }
                Spacer()
                SButton("Cancel") { onCancel() }
                SButton(needsSignIn ? "Continue to sign-in" : "Add instance", prominent: true) {
                    guard var c = picked else { return }
                    c.instanceId = instanceId
                    c.label = name.isEmpty ? c.label : name
                    c.enabled = true
                    onAdd(c, useAccent ? String(format: "%06X", ThemeEditorSheet.hex(accent)) : nil)
                    if needsSignIn { added = c; step = 3 } else { onCancel() }
                }
                .disabled(!idValid)
            }
        }
    }

    /// T3 : Codex et Claude Code demandent une connexion après l'ajout (« Continue to sign-in »).
    private var signInKind: String? {
        let k = (added ?? picked)?.driverKind ?? (step == 3 ? "codex" : nil)
        return k == "codex" || k == "claude" ? k : nil
    }
    private var needsSignIn: Bool { signInKind != nil }
    private var signInCommand: String? {
        guard let k = signInKind else { return nil }
        let c = added ?? picked
        return ProviderRecipes.signIn(k, binary: c?.binaryPath ?? "", method: "default")
    }
    private var agentName: String { signInKind == "claude" ? "Claude" : "Codex" }

    private var signInStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sign in to \(agentName)").font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            Text(startedSignIn ? "Complete sign-in in Terminal. This page updates when you are done." : "The instance was added. Sign in now, or later from its Account row.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            if let cmd = signInCommand {
                Text(cmd).font(.system(size: 12, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading).sField()
                    .accessibilityLabel("Sign-in command")
                HStack(spacing: 8) {
                    // Agit sur la machine : ouvre Terminal et lance la connexion du CLI.
                    SButton(signInKind == "codex" ? "Continue with ChatGPT" : "Sign in to \(agentName)", prominent: true) {
                        startedSignIn = true
                        SettingsShell.runInTerminal(cmd)
                    }
                    SSmallButton("Copy sign-in command", icon: "copy") { SettingsShell.copy(cmd) }
                    if startedSignIn { SButton("Cancel sign-in") { startedSignIn = false } }
                }
            }
            HStack {
                Spacer()
                SButton("Done") { onCancel() }
            }
        }
    }

    private func field<C: View>(_ title: String, _ detail: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            if !detail.isEmpty { Text(detail).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)) }
            content()
        }
    }

    private func uniqueId(_ kind: String) -> String {
        var n = 2
        var id = "\(kind)_work"
        while existingIds.contains(id) { id = "\(kind)_work\(n)"; n += 1 }
        return id
    }
}
