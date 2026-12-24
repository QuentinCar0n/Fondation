import SwiftUI
import Security
import FondationKit

// Source control et issue trackers, iOS :
// - SourceControlProvidersSection.tsx : section par environnement (« Source control providers · <env> »
//   dès qu'il y a plusieurs environnements), ligne SettingsProviderRow appuyable (« Manage <provider> »),
//   formulaire SourceControlTokenForm (« <provider> token », Host, « Create a token », Remove, Save).
// - SettingsSourceControlDetailRouteScreens.tsx : page « Provider », section « Credentials » / « Token ».
// La section « Sign in » (SourceControlSignInSection.tsx, app GitHub hébergée) n'apparaît que si
//   le serveur annonce appSignIn : voir MobileSettingsSourceControlStates.swift (app GitHub configurée sur le démon).
// - IssueTrackerSection.tsx : « Issue trackers · <env> », IssueTrackerCredentialForm (Create one,
//   Disconnect, Connect / Replace, erreur « The request failed. »), section « Another account ».
// Les jetons restent dans le trousseau de l'appareil (kSecClassGenericPassword, ThisDeviceOnly) : jamais
// envoyés à un service, jamais affichés ni journalisés. Aucune connexion réelle n'est faite.

// MARK: - Trousseau

enum MSKeychain {
    private static let service = "fondation.mobile.credentials"

    /// Stockage de test (Debug seulement, jeton `test-keychain`) : un build simulateur non signé n'a pas
    /// accès au trousseau (errSecMissingEntitlement). En Release, MSTest.on est toujours faux.
    private static var testStore: [String: String]? {
        get { MSTest.on("test-keychain") ? (UserDefaults.standard.dictionary(forKey: "fondation.test.keychain") as? [String: String] ?? [:]) : nil }
        set { if MSTest.on("test-keychain") { UserDefaults.standard.set(newValue, forKey: "fondation.test.keychain") } }
    }

    @discardableResult
    static func save(_ account: String, _ value: String) -> Bool {
        if var store = testStore {
            store[account] = value.isEmpty ? nil : value
            testStore = store
            return true
        }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func has(_ account: String) -> Bool {
        if let store = testStore { return store[account] != nil }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: false]
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    /// Valeur enregistrée (jamais affichée ni journalisée : envoyée seulement au service concerné).
    static func read(_ account: String) -> String? {
        if let store = testStore { return store[account] }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Comptes enregistrés qui commencent par `prefix` (hôtes d'un fournisseur, comptes d'un traqueur).
    static func accounts(prefix: String) -> [String] {
        if let store = testStore { return store.keys.filter { $0.hasPrefix(prefix) }.sorted() }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0.hasPrefix(prefix) }.sorted()
    }
}

// MARK: - Fournisseurs

/// Définition des identifiants d'un hôte (source-control-*/definition.ts, credentials).
struct MSHostCredentials {
    let cliName: String, cliLabel: String, tokenEnvVar: String, tokenAccess: String, publicHost: String
    let newTokenPath: String

    static func of(_ kind: String) -> MSHostCredentials? {
        switch kind {
        case "github":
            return .init(cliName: "gh", cliLabel: "GitHub CLI", tokenEnvVar: "GH_TOKEN",
                         tokenAccess: "read and write access to pull requests and contents", publicHost: "github.com",
                         newTokenPath: "/settings/personal-access-tokens/new")
        case "gitlab":
            return .init(cliName: "glab", cliLabel: "GitLab CLI", tokenEnvVar: "GITLAB_TOKEN",
                         tokenAccess: "the api scope", publicHost: "gitlab.com",
                         newTokenPath: "/-/user_settings/personal_access_tokens")
        default: return nil
        }
    }
}

/// SettingsProviderRow avec appui (« Manage <provider> ») et interrupteur.
struct MSManagedProviderRow<Destination: View>: View {
    let icon: String
    let label: String
    let detail: String?
    let description: String
    let ready: Bool
    let separated: Bool
    let toggleLabel: String
    @Binding var isOn: Bool
    @ViewBuilder var destination: Destination

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator(icon: true) }
            HStack(spacing: 12) {
                NavigationLink { destination.modifier(MobileHidesDock()) } label: {
                    HStack(spacing: MSMetrics.rowIconGap) {
                        Image(systemName: icon).glyphFont(17).frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                        TextStack(spacing: 4) { // the state goes under the name at the accessibility sizes (#21)
                            Text(label).textFont(MSType.body).textLines(1, large: 3)
                            Spacer(minLength: 0)
                            Text(ready ? (detail ?? "") : "Not installed").textFont(MSType.footnote).foregroundStyle(MStyle.muted).textLines(1, large: 3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        MSChevron()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Manage \(label)")
                .accessibilityHint(description)
                .accessibilityAddTraits(.isButton)
                Toggle(toggleLabel, isOn: $isOn).labelsHidden().tint(MStyle.primary).accessibilityLabel(toggleLabel)
            }
            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
            .frame(minHeight: MSMetrics.hig.minRow)
            .foregroundStyle(ready ? MStyle.fg : MStyle.muted)
        }
    }
}

/// Titre « Provider », section « Token » (pas de Sign in).
struct MobileSourceControlProviderPage: View {
    @Bindable var store: FondationStoreViewModel
    let kind: String
    let label: String
    let environmentLabel: String
    @State private var reached = false

    var body: some View {
        MSPage(spacing: 21) {
            if MobileReconnectRules.replacesPage(connected: store.isConnected, loaded: reached) {
                MSNote(msUnavailableText)
            } else if let c = MSHostCredentials.of(kind) {
                MSSourceControlSignInSection(store: store, kind: kind)
                // Sous un Sign in d'app (GitHub), la section du jeton devient « Or use your own credentials ».
                MSSection(kind == "github" ? "Or use your own credentials" : "Token") {
                    MSSourceControlTokenForm(kind: kind, label: label, credentials: c, canSave: store.isConnected)
                }
            } else {
                MSNote("\(label) on \(environmentLabel) has no credentials to set here.")
            }
        }
        .mobileKeepsPage(store, reached: $reached)
        .msPageChrome("Provider")
    }
}

/// SourceControlTokenForm, jeton gardé dans le trousseau par hôte.
struct MSSourceControlTokenForm: View {
    let kind: String
    let label: String
    let credentials: MSHostCredentials
    /// False during a cut: the token being typed stays, only Save waits.
    var canSave = true
    @State private var host = ""
    @State private var draft = ""
    @State private var savedHosts: [String] = []
    @State private var failure: String?
    @State private var saving = false

    private var target: String { host.trimmingCharacters(in: .whitespaces).lowercased() }
    private func account(_ h: String) -> String { "sourceControl.\(kind).\(h)" }
    private var saved: Bool { savedHosts.contains(target) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Host").textFont(MSType.footnoteMedium).foregroundStyle(MStyle.muted)
                TextField(credentials.publicHost, text: $host)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .msInnerField()
                    .accessibilityLabel("Host")
            }
            SecureField(saved ? "Saved. Enter a new token to replace it" : "Token", text: $draft)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(.horizontal, 12).frame(minHeight: 44)
                .msInnerField()
                .accessibilityLabel("\(label) token")
                .accessibilityHint("Needs \(credentials.tokenAccess).")
                .onSubmit { if canSave, !draft.trimmingCharacters(in: .whitespaces).isEmpty { save(draft) } }
            if !savedHosts.isEmpty {
                Text("Saved for \(savedHosts.joined(separator: ", ")).")
                    .textFont(MSType.footnote).foregroundStyle(MStyle.muted)
            }
            if let failure { Text(failure).textFont(MSType.footnote).foregroundStyle(MStyle.danger).textSelection(.enabled) }
            HStack(spacing: 8) {
                Spacer()
                if let url = URL(string: "https://\(target.isEmpty ? credentials.publicHost : target)\(credentials.newTokenPath)") {
                    Link("Create a token", destination: url).textFont(15, weight: .medium).foregroundStyle(MStyle.primary)
                        .padding(.horizontal, 8).frame(minHeight: 36)
                }
                if saved {
                    Button("Remove") { save("") }
                        .buttonStyle(.bordered).disabled(saving)
                }
                Button("Save") { save(draft) }
                    .fAccentProminentButton(glass: false)
                    .disabled(saving || !canSave || target.isEmpty || draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(MSMetrics.innerPad)
        .onAppear {
            if host.isEmpty { host = credentials.publicHost }
            reload()
        }
    }

    private func reload() {
        let prefix = "sourceControl.\(kind)."
        savedHosts = MSKeychain.accounts(prefix: prefix).map { String($0.dropFirst(prefix.count)) }
    }

    private func save(_ token: String) {
        guard !target.isEmpty else { return }
        saving = true
        failure = nil
        if MSKeychain.save(account(target), token.trimmingCharacters(in: .whitespacesAndNewlines)) {
            draft = ""
        } else {
            failure = "Could not save the token in the keychain."
        }
        reload()
        saving = false
    }
}

// MARK: - Issue trackers

/// Libellé d'identifiant par traqueur (credential.label, helpUrl).
enum MSTrackerCredential {
    static func label(_ kind: String) -> String { kind == "jira" ? "API token" : "Personal API key" }
    static func helpURL(_ kind: String) -> URL? {
        switch kind {
        case "linear": return URL(string: "https://linear.app/settings/account/security")
        case "jira": return URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")
        default: return nil
        }
    }
    static func account(_ kind: String, _ index: Int) -> String { "issueTracker.\(kind).\(index)" }
    static func savedCount(_ kind: String) -> Int { MSKeychain.accounts(prefix: "issueTracker.\(kind).").count }

    /// issueTrackerSummary (non connecté) ; connecté : la clé est seulement gardée sur l'appareil.
    static func summary(_ kind: String) -> String {
        let n = savedCount(kind)
        if n == 0 {
            let c = label(kind).split(separator: " ").map { $0 == $0.uppercased() ? String($0) : $0.lowercased() }.joined(separator: " ")
            return "Not connected. Add your \(c) to list its issues."
        }
        return n == 1 ? "Key saved on this device." : "\(n) keys saved on this device."
    }
}

/// SettingsIssueTrackerRouteScreen.
struct MobileIssueTrackerPage: View {
    @Bindable var store: FondationStoreViewModel
    let kind: String
    let label: String
    @State private var count = 0
    @State private var refresh = 0
    @State private var reached = false

    var body: some View {
        MSPage(spacing: 21) {
          if MobileReconnectRules.replacesPage(connected: store.isConnected, loaded: reached) {
            MSNote(msUnavailableText)
          } else {
            MSSection(MSTrackerCredential.label(kind), footer: "Stays in this device's keychain.") {
                MSIssueTrackerCredentialForm(kind: kind, index: 0, addAccount: false, canSave: store.isConnected) { count = MSTrackerCredential.savedCount(kind); refresh += 1 }
            }
            if count > 0 {
                MSIssueTrackerProjectsSection(store: store, kind: kind, label: label, refreshKey: refresh)
            }
            if count > 0 {
                MSSection("Another account") {
                    MSIssueTrackerCredentialForm(kind: kind, index: count, addAccount: true, canSave: store.isConnected) { count = MSTrackerCredential.savedCount(kind) }
                }
            }
          }
        }
        .mobileKeepsPage(store, reached: $reached)
        .msPageChrome(label)
        .onAppear { count = MSTrackerCredential.savedCount(kind) }
    }
}

/// IssueTrackerCredentialForm.
struct MSIssueTrackerCredentialForm: View {
    let kind: String
    let index: Int
    let addAccount: Bool
    var canSave = true
    let onChange: () -> Void
    @State private var draft = ""
    @State private var failure: String?
    @State private var busy = false
    @State private var connected = false

    private var replacing: Bool { connected && !addAccount }

    var body: some View {
        let credential = MSTrackerCredential.label(kind)
        VStack(alignment: .leading, spacing: 12) {
            SecureField(replacing ? "Saved. Enter a new value to replace it" : credential, text: $draft)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(.horizontal, 12).frame(minHeight: 44)
                .msInnerField()
                .accessibilityLabel(credential)
                .onSubmit { if canSave, !draft.trimmingCharacters(in: .whitespaces).isEmpty { submit(draft) } }
                .disabled(busy)
            if let failure { Text(failure).textFont(MSType.footnote).foregroundStyle(MStyle.danger).textSelection(.enabled) }
            HStack(spacing: 8) {
                Spacer()
                if let url = MSTrackerCredential.helpURL(kind) {
                    Link("Create one", destination: url).textFont(15, weight: .medium).foregroundStyle(MStyle.primary)
                        .padding(.horizontal, 8).frame(minHeight: 36)
                }
                if replacing {
                    Button("Disconnect") { submit(nil) }.buttonStyle(.bordered).disabled(busy)
                }
                Button(replacing ? "Replace" : "Connect") { submit(draft) }
                    .fAccentProminentButton(glass: false)
                    .disabled(busy || !canSave || draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(MSMetrics.innerPad)
        .onAppear { connected = MSKeychain.has(MSTrackerCredential.account(kind, index)) }
    }

    private func submit(_ value: String?) {
        busy = true
        failure = nil
        let ok = !MSTest.on("tracker-fail") && MSKeychain.save(MSTrackerCredential.account(kind, index), value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        busy = false
        guard ok else { failure = "The request failed."; return }
        draft = ""
        connected = value != nil && !addAccount
        onChange()
    }
}
