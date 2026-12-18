import AppKit
import FondationKit
import SwiftUI

// Settings > Providers : comportements T3 (ProviderSettingsPanel.tsx, ProviderInstanceCard.tsx,
// ProviderModelsSection.tsx, ProviderSettingsForm.tsx, CodexSetupSection.tsx) que la page Mac
// n'avait pas : erreurs d'écriture réelles, lecture seule (403), états sans environnement,
// arguments de lancement ligne par ligne, validation des modèles personnalisés, filtre des modèles.

/// Écritures de configuration avec le code HTTP, pour signaler les vrais échecs comme T3.
@MainActor
enum ProviderSettingsWriter {
    /// Code HTTP (0 : pas de réponse) et message renvoyé par le daemon.
    static func request(_ store: FondationStoreViewModel, _ path: String, method: String, body: Data? = nil) async -> (Int, String) {
        var req = URLRequest(url: store.baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 15
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), let http = r as? HTTPURLResponse else { return (0, "") }
        return (http.statusCode, String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Description T3 d'un échec : message du daemon, sinon « The settings update failed. » ;
    /// 403 : la session peut lire mais pas modifier.
    static func failureDescription(code: Int, message: String, environment: String) -> String {
        if code == 403 { return "This session can view \(environment)'s providers but can't change their settings." }
        return message.isEmpty || message.hasPrefix("<") ? "The settings update failed." : message
    }

    /// T3 persistProviderInstance (upsert) : toast « Could not update provider instance » en cas d'échec.
    @discardableResult
    static func upsert(_ store: FondationStoreViewModel, _ cfg: ProviderInstanceConfig, environment: String,
                       failureTitle: String = "Could not update provider instance") async -> Bool {
        let (code, msg) = await request(store, "api/providers", method: "POST", body: try? JSONEncoder().encode(cfg))
        await store.refreshProviders()
        guard (200..<300).contains(code) else {
            _ = ToastCenter.shared.show(.error, failureTitle, description: failureDescription(code: code, message: msg, environment: environment))
            return false
        }
        return true
    }

    /// T3 persistProviderInstance (remove) : toast « Could not delete provider instance ».
    @discardableResult
    static func delete(_ store: FondationStoreViewModel, _ instanceId: String, environment: String) async -> Bool {
        let pending = ToastCenter.shared.show(.loading, "Deleting", description: instanceId)
        let (code, msg) = await request(store, "api/providers/\(instanceId)", method: "DELETE")
        ToastCenter.shared.dismiss(pending)
        await store.refreshProviders()
        guard (200..<300).contains(code) else {
            _ = ToastCenter.shared.show(.error, "Could not delete provider instance", description: failureDescription(code: code, message: msg, environment: environment))
            return false
        }
        return true
    }

    /// Lance une commande de mise à jour en arrière-plan, sans ouvrir Terminal.
    /// Le témoin reçoit le code de sortie ; la sortie complète va dans un journal temporaire.
    @discardableResult
    static func runUpdate(_ command: String, instanceId: String? = nil) -> Bool {
        let tag = UUID().uuidString.prefix(8)
        let tmp = FileManager.default.temporaryDirectory
        let marker = tmp.appendingPathComponent("fondation-update-\(tag).done")
        let log = tmp.appendingPathComponent("fondation-update-\(tag).log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil),
              let out = try? FileHandle(forWritingTo: log) else {
            _ = ToastCenter.shared.show(.error, "Could not update provider", description: "The provider update command could not be started.")
            return false
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Shell de connexion : même PATH que dans Terminal (npm, brew, ~/.local/bin).
        process.arguments = ["-l", "-c", command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = out
        process.terminationHandler = { p in
            try? out.close()
            try? "\(p.terminationStatus)".write(to: marker, atomically: true, encoding: .utf8)
        }
        do {
            try process.run()
        } catch {
            try? out.close()
            _ = ToastCenter.shared.show(.error, "Could not update provider", description: "The provider update command could not be started.")
            return false
        }
        _ = ToastCenter.shared.show(.info, "Updating in the background", description: command)
        if let instanceId { ProviderUpdateTracker.shared.track(instanceId, marker: marker, log: log) }
        return true
    }
}

/// Placeholder T3 quand la page ne peut pas afficher de fournisseurs (ProviderSettingsPlaceholder).
struct ProviderSettingsPlaceholder: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 6) {
            LucideIcon(name: "monitor", size: 20).foregroundStyle(SettingsColors.muted(scheme))
            Text(title).font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            Text(detail).font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme)).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .accessibilityElement(children: .combine)
    }

    /// nil : la page peut s'afficher. Sinon le titre et le texte T3 de l'état courant.
    static func state(connected: Bool, configsLoaded: Bool, hasProviders: Bool, environment: String) -> (String, String)? {
        if !connected {
            return hasProviders
                ? ("Device unavailable", "Reconnect this device to set up its provider, or select another device.")
                : ("Provider settings are unavailable", "Connect an execution environment before configuring providers.")
        }
        if !configsLoaded && !hasProviders { return ("Loading provider settings", "Waiting for \(environment)'s configuration.") }
        return nil
    }
}

/// T3 ProviderSettingsForm `args` : un argument littéral par ligne, dans l'ordre de lancement.
struct ProviderArgsEditor: View {
    @Environment(\.colorScheme) private var scheme
    let args: [String]
    let onCommit: ([String]) -> Void
    @State private var rows: [String] = []
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows.indices, id: \.self) { i in
                HStack(spacing: 6) {
                    STextField(placeholder: "--flag", text: Binding(get: { rows[safe: i] ?? "" }, set: { if i < rows.count { rows[i] = $0 } }),
                               width: 230, mono: true) { commit() }
                        .accessibilityLabel("Argument \(i + 1)")
                    SIconButton(icon: "trash-2", label: "Remove argument \(i + 1)") { rows.remove(at: i); commit() }
                }
            }
            SSmallButton("Add argument", icon: "plus") { rows.append("") }
            Text("One literal argument per row, in launch order.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        }
        .onAppear { if !loaded { rows = args; loaded = true } }
        .onChange(of: args) { _, v in rows = v }
    }

    private func commit() {
        let clean = rows.filter { !$0.isEmpty }
        if clean != args { onCommit(clean) }
    }
}

/// T3 ProviderModelsSection : ajout d'un modèle personnalisé validé (mêmes règles que le daemon,
/// `fondation_providers::custom_models`), puis filtre de la liste.
enum ProviderCustomModels {
    static let maxLength = 256

    /// Message T3 de refus, nil si le slug peut être ajouté.
    static func error(_ slug: String, builtIn: [String], existing: [String]) -> String? {
        let s = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "Enter a model slug." }
        if s.count > maxLength { return "Model slugs must be \(maxLength) characters or less." }
        if builtIn.contains(s) { return "That model is already built in." }
        if existing.contains(s) { return "That model is already in the list." }
        return nil
    }
}

struct ProviderCustomModelAdder: View {
    @Environment(\.colorScheme) private var scheme
    let builtIn: [String]
    let existing: [String]
    let onAdd: (String) -> Void
    @State private var draft = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                STextField(placeholder: "provider/model-slug", text: $draft, width: nil, mono: true) { add() }
                    .accessibilityLabel("Custom model slug")
                SSmallButton("Add", icon: "plus") { add() }
            }
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.hex(0xF87171)) }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .onChange(of: draft) { _, _ in error = nil }
    }

    private func add() {
        if let e = ProviderCustomModels.error(draft, builtIn: builtIn, existing: existing) { error = e; return }
        onAdd(draft.trimmingCharacters(in: .whitespacesAndNewlines))
        draft = ""
    }
}

/// Champ « Filter models » au-dessus de la liste (T3), avec « No models match. ».
struct ProviderModelFilterField: View {
    @Binding var query: String
    var body: some View {
        STextField(placeholder: "Filter models", text: $query, width: nil)
            .accessibilityLabel("Filter models")
            .padding(.horizontal, 16).padding(.vertical, 8)
    }

    static func matches(_ m: ModelDescriptor, _ q: String) -> Bool {
        q.isEmpty || m.label.localizedCaseInsensitiveContains(q) || m.id.localizedCaseInsensitiveContains(q)
    }
}

/// Config enregistrée dont le driver n'est pas dans ce build (T3 « not available in this build »).
struct ProviderUnavailableDriverRow: View {
    @Environment(\.colorScheme) private var scheme
    let config: ProviderInstanceConfig
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(config.label.isEmpty ? config.instanceId : config.label).font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            Text("This instance uses \(config.driverKind), which is not available in this build. Its configuration is preserved.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}
