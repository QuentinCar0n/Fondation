import FondationKit
import SwiftUI

/// Référence de secret d'une variable fournisseur (T3 `SecretReference`) : lue par le démon au
/// lancement du tour (`secret_providers.rs`), jamais renvoyée à l'app.
struct SecretRefW3: Codable, Hashable {
    var provider: String
    var reference: String
}

/// Fournisseurs de secrets de l'environnement (KV `secretProviders`, routes `/api/secret-providers`).
@MainActor @Observable
final class SecretProvidersModel {
    static let shared = SecretProvidersModel()

    struct Use: Hashable { let instance: String; let name: String }
    struct Entry: Identifiable, Hashable {
        let id: String
        let kind: String
        let label: String
        let account: String
        let uses: [Use]
    }

    var entries: [Entry] = []
    var opInstalled = true
    var loaded = false
    var loadFailed = false

    func load(_ base: URL) async {
        let (code, data) = await W3HTTP.send(base, "api/secret-providers")
        guard code == 200 else { loadFailed = !loaded; return }
        let o = W3HTTP.object(data)
        opInstalled = o["op_installed"] as? Bool ?? true
        entries = (o["providers"] as? [[String: Any]] ?? []).compactMap { p in
            guard let id = p["id"] as? String, let c = p["config"] as? [String: Any] else { return nil }
            let uses = (p["uses"] as? [[String: Any]] ?? []).map { Use(instance: $0["instance"] as? String ?? "", name: $0["name"] as? String ?? "") }
            return Entry(id: id, kind: c["kind"] as? String ?? "", label: c["label"] as? String ?? id,
                         account: c["account"] as? String ?? "", uses: uses)
        }
        loaded = true
        loadFailed = false
    }

    /// Identifiant dérivé du nom (T3 `SecretProviderSlug`), suffixé s'il est déjà pris.
    func newId(for label: String) -> String {
        var base = String(label.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        if base.isEmpty || !(base.first?.isASCII ?? false) { base = "onepassword" }
        base = String(base.prefix(56))
        var id = base, n = 2
        while entries.contains(where: { $0.id == id }) { id = "\(base)-\(n)"; n += 1 }
        return id
    }

    @discardableResult
    func save(_ base: URL, id: String, label: String, account: String) async -> String? {
        let (code, data) = await W3HTTP.send(base, "api/secret-providers/\(id)", method: "PUT",
                                             json: ["kind": "one_password", "label": label, "account": account])
        if code == 200 { await load(base); return nil }
        return code == 0 ? "Could not reach the server" : (String(data: data, encoding: .utf8) ?? "Error \(code)")
    }

    func remove(_ base: URL, id: String) async -> Bool {
        let (code, _) = await W3HTTP.send(base, "api/secret-providers/\(id)", method: "DELETE")
        await load(base)
        return code == 200
    }

    /// `nil` = résolu, sinon le détail de l'échec. La valeur ne quitte jamais le démon.
    func check(_ base: URL, _ ref: SecretRefW3) async -> String? {
        let (code, data) = await W3HTTP.send(base, "api/secret-providers/check", method: "POST",
                                             json: ["provider": ref.provider, "reference": ref.reference], timeout: 40)
        guard code == 200 else { return "Could not reach the server" }
        let o = W3HTTP.object(data)
        return o["status"] as? String == "resolved" ? nil : (o["detail"] as? String ?? "Could not reach the server")
    }
}

/// Réglages > Secrets (T3 `SecretsSettingsPanel`) : comptes 1Password dont les variables
/// fournisseur peuvent lire leurs valeurs.
struct SecretsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var model = SecretProvidersModel.shared
    @State private var editing: SecretProvidersModel.Entry?
    @State private var adding = false
    @State private var removing: SecretProvidersModel.Entry?

    var body: some View {
        Text("Secrets").font(SFont.ui(16, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
        SSection("Secret providers", subtitle: "Provider variables can read their values from these accounts when an agent starts.", accessory: {
            SButton("Add provider", systemImage: "plus") { adding = true }
        }) {
            if model.loadFailed {
                SRow("Connect an environment to manage the secret providers its provider variables read from.")
            } else if model.entries.isEmpty {
                SRow("No secret providers configured.", "Add a 1Password account, then pick it as the source of a provider variable.")
            }
            ForEach(model.entries) { e in
                SRow(e.label, e.kind == "one_password" ? "1Password · \(e.account)" : "Unsupported provider (\(e.kind))") {
                    HStack(spacing: 4) {
                        if e.kind == "one_password" { SButton("Edit") { editing = e } }
                        SButton("Remove") { removing = e }
                    }
                }
            }
            if model.loaded && !model.opInstalled {
                SMuted("The 1Password CLI (op) is not installed on this environment. Variables that read from it stay unset until it is.")
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
        .task { await model.load(store.baseURL) }
        .sheet(isPresented: $adding) {
            SecretProviderSheet(store: store, existing: nil) { adding = false }
        }
        .sheet(item: $editing) { e in
            SecretProviderSheet(store: store, existing: e) { editing = nil }
        }
        .alert(removing.map { "Remove \($0.label)?" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { e in
            Button("Cancel", role: .cancel) { removing = nil }
            Button("Remove provider", role: .destructive) {
                Task {
                    if !(await model.remove(store.baseURL, id: e.id)) {
                        ToastCenter.shared.show(.error, "Could not remove the secret provider", description: "")
                    }
                }
            }
        } message: { e in
            if e.uses.isEmpty {
                Text("Nothing reads from \(e.label). The secrets themselves are untouched.")
            } else {
                Text("These read from \(e.label) and will be unset. The secrets themselves are untouched.\n\n" + e.uses.map { "\($0.name) (\($0.instance))" }.joined(separator: "\n"))
            }
        }
    }
}

/// Fenêtre « Add a 1Password provider » / édition (T3 `SecretProviderDialog`).
struct SecretProviderSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let existing: SecretProvidersModel.Entry?
    let onClose: () -> Void
    @State private var label = ""
    @State private var account = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "Add a 1Password provider" : "Edit \(existing?.label ?? "")")
                .font(SFont.ui(15, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
            VStack(alignment: .leading, spacing: 6) {
                Text("Name").font(SFont.ui(12, .medium))
                STextField(placeholder: "Work", text: $label, width: nil)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Account").font(SFont.ui(12, .medium))
                STextField(placeholder: "my.1password.com", text: $account, width: nil, mono: true)
                SMuted("The account shorthand, sign-in address without https://, or ID that op account list shows.")
            }
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.removed) }
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton(existing == nil ? "Add provider" : "Save", prominent: true) { Task { await save() } }
                    .disabled(saving || label.trimmingCharacters(in: .whitespaces).isEmpty || account.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { label = existing?.label ?? ""; account = existing?.account ?? "" }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let m = SecretProvidersModel.shared
        let id = existing?.id ?? m.newId(for: label)
        if let e = await m.save(store.baseURL, id: id, label: label.trimmingCharacters(in: .whitespaces),
                                account: account.trimmingCharacters(in: .whitespaces)) {
            error = e
        } else {
            onClose()
        }
    }
}

/// Source d'une variable fournisseur : « Value » (saisie) ou un fournisseur de secrets, avec la
/// référence `op://…` et le bouton de vérification (T3 `SecretSourceInput`).
struct ProviderSecretSource: View {
    @Binding var secret: SecretRefW3?
    let label: String
    let baseURL: URL?
    let onSave: () -> Void
    @State private var model = SecretProvidersModel.shared
    @State private var reference = ""
    @State private var rejected = false
    @State private var check: String?? = .none
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            row
            if rejected {
                Text("Enter a valid secret reference.").font(SFont.ui(11)).foregroundStyle(T3.removed)
                    .accessibilityAddTraits(.isStaticText)
            }
        }
        .onAppear { reference = secret?.reference ?? "" }
        .onChange(of: secret?.reference) { _, r in if let r, r != reference, !rejected { reference = r } }
        .task { if !model.loaded, let baseURL { await model.load(baseURL) } }
    }

    private var row: some View {
        HStack(spacing: 6) {
            Menu {
                Button("Value") { secret = nil; onSave() }
                ForEach(model.entries.filter { $0.kind == "one_password" }) { e in
                    Button(e.label) {
                        if secret?.provider != e.id { secret = SecretRefW3(provider: e.id, reference: secret?.reference ?? ""); check = .none }
                    }
                }
            } label: {
                LucideIcon(name: secret == nil ? "type" : "key-round", size: 13)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("\(label) source")
            .help(secret.flatMap { s in model.entries.first { $0.id == s.provider }?.label } ?? "Value")
            if secret != nil {
                TextField("op://Vault/Item/field", text: $reference)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                    .accessibilityLabel("\(label) reference")
                    .onSubmit(commit)
                if !rejected && !(secret?.reference.isEmpty ?? true) {
                    Button { Task { await runCheck() } } label: {
                        if checking { ProgressView().controlSize(.small) }
                        else if case .some(.none) = check { Image(systemName: "checkmark").foregroundStyle(T3.added) }
                        else if case .some(.some) = check { Image(systemName: "exclamationmark.triangle").foregroundStyle(T3.removed) }
                        else { Image(systemName: "checkmark.shield") }
                    }
                    .buttonStyle(.plain).disabled(checking)
                    .help(checkHelp)
                    .accessibilityLabel(checkA11y)
                }
            }
        }
    }

    private var checkHelp: String {
        switch check {
        case .none: checking ? "Checking the secret" : "Check that the secret resolves"
        case .some(.none): "Secret resolved"
        case .some(.some(let d)): d
        }
    }

    private var checkA11y: String {
        switch check {
        case .some(.some(let d)): "\(label) failed: \(d)"
        case .some(.none): "\(label) resolved"
        case .none: "Check \(label)"
        }
    }

    private func commit() {
        let t = reference.trimmingCharacters(in: .whitespaces)
        guard var s = secret else { return }
        if t.isEmpty { rejected = false; return }
        guard t.count <= 1024, !t.contains("\n"), t.hasPrefix("op://") else { rejected = true; return }
        rejected = false
        s.reference = t
        secret = s
        check = .none
        onSave()
    }

    private func runCheck() async {
        guard let s = secret, let baseURL else { return }
        checking = true
        let r = await model.check(baseURL, s)
        check = .some(r)
        checking = false
    }
}
