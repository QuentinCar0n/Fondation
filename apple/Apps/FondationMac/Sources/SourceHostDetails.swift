import AppKit
import SwiftUI
import FondationKit

/// Détails dépliés d'un hébergeur (T3 SourceControlAccountSettings + SourceControlTokenSettings) :
/// compte (Active <host> account / Account n), « Or use your own credentials », Host + Token, Save / Remove.
struct SourceHostDetails: View {
    @Environment(\.colorScheme) private var scheme
    let host: SourceHost
    /// Sortie de la sonde (vide = indisponible).
    let status: String
    let hideAccounts: Bool

    @AppStorage private var account: String
    @AppStorage private var tokenHost: String
    @State private var token = ""
    @State private var saved = false
    /// Linear a refusé la clé enregistrée (T3 « Credential rejected »).
    @State private var rejected = false

    init(host: SourceHost, status: String, hideAccounts: Bool) {
        self.host = host
        self.status = status
        self.hideAccounts = hideAccounts
        _account = AppStorage(wrappedValue: "", "pref.sc.account.\(host.id)")
        _tokenHost = AppStorage(wrappedValue: Self.defaultHost(host.id), "pref.sc.tokenHost.\(host.id)")
        _extraAccounts = AppStorage(wrappedValue: 0, "pref.sc.extraAccounts.\(host.id)")
    }

    static func defaultHost(_ id: String) -> String {
        switch id {
        case "github": "github.com"
        case "gitlab": "gitlab.com"
        case "bitbucket": "bitbucket.org"
        case "azure": "dev.azure.com"
        case "gitcafe": "git.cafe"
        case "linear": "linear.app"
        case "jira": "atlassian.net"
        default: ""
        }
    }

    private var vaultKey: String { "sc.token.\(host.id).\(tokenHost)" }

    /// Hôtes détectés dans la sortie de la sonde (« Logged in to github.com account NAME »), dans l'ordre.
    private var signedInHosts: [String] {
        var out: [String] = []
        for line in status.components(separatedBy: "\n") {
            guard let r = line.range(of: "Logged in to ") else { continue }
            let h = line[r.upperBound...].split(separator: " ").first.map(String.init) ?? ""
            if !h.isEmpty, !out.contains(h) { out.append(h) }
        }
        return out
    }

    /// T3 `hosts[host].enabled` : un hôte coupé n'est plus proposé pour ce fournisseur.
    static func hostEnabledKey(_ id: String, _ host: String) -> String { "pref.sc.hostEnabled.\(id).\(host)" }
    private func hostEnabled(_ host: String) -> Binding<Bool> {
        Binding(get: { UserDefaults.standard.object(forKey: Self.hostEnabledKey(self.host.id, host)) as? Bool ?? true },
                set: { UserDefaults.standard.set($0, forKey: Self.hostEnabledKey(self.host.id, host)); hostTick += 1 })
    }
    @State private var hostTick = 0
    /// Comptes supplémentaires d'un gestionnaire de tickets (T3 « Another account ») : jetons au trousseau.
    @AppStorage private var extraAccounts: Int
    @State private var addingAccount = false
    @State private var extraToken = ""

    /// Comptes détectés dans la sortie de la sonde (« Logged in to github.com account NAME »).
    private var accounts: [String] {
        status.components(separatedBy: "\n").compactMap { line in
            guard let r = line.range(of: "account ") else { return nil }
            let rest = line[r.upperBound...].split(separator: " ").first.map(String.init) ?? ""
            return rest.isEmpty ? nil : rest
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SMuted(host.hint)
            if !host.issues, signedInHosts.count > 0 {
                ForEach(signedInHosts, id: \.self) { h in
                    HStack {
                        Text(h).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                        Spacer()
                        SSwitch(isOn: hostEnabled(h), label: "Use \(host.name) on \(h)")
                    }
                    .id("\(h)-\(hostTick)")
                }
            }
            if !host.issues, !status.isEmpty {
                HStack {
                    Text("Account").font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                    Spacer()
                    SPicker(value: $account, options: accountOptions, width: 240, label: "\(host.name) account for \(tokenHost)")
                        .disabled(!hostEnabled(tokenHost).wrappedValue)
                }
                if !account.isEmpty, !accounts.isEmpty, !accounts.contains(account) {
                    HStack(spacing: 8) {
                        Text("The chosen login is no longer signed in, so the active \(cli.name) login is used.")
                            .font(SFont.ui(12)).foregroundStyle(T3.hex(0xF59E0B))
                        Spacer()
                        SSmallButton("Use active login") { account = "" }
                    }
                }
            }
            if !host.issues, !status.isEmpty, accounts.isEmpty, host.id != "origin" {
                Text("Sign in with \(cli.login) on the server host, then rescan to choose accounts here.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            }
            if !host.issues, !status.isEmpty {
                HStack(spacing: 12) {
                    Rectangle().fill(SettingsColors.fieldBorder(scheme)).frame(height: 1)
                    Text("Or use your own credentials").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize()
                    Rectangle().fill(SettingsColors.fieldBorder(scheme)).frame(height: 1)
                }
            }
            if host.issues {
                HStack(spacing: 6) {
                    SMuted("Stored on the server.")
                    if let url = cli.tokenURL(Self.defaultHost(host.id)) {
                        Button { NSWorkspace.shared.open(url) } label: {
                            HStack(spacing: 3) {
                                Text("Create one").font(SFont.ui(12, .medium))
                                LucideIcon(name: "external-link", size: 11)
                            }
                        }
                        .buttonStyle(.plain).foregroundStyle(SettingsColors.strong(scheme))
                    }
                    if rejected {
                        Text("Credential rejected").font(SFont.ui(11, .medium)).foregroundStyle(.white)
                            .padding(.horizontal, 6).frame(height: 18).background(Capsule().fill(T3.hex(0xDC2626)))
                    }
                }
            }
            HStack(spacing: 6) {
                Text("Create a token with read and write access to pull requests and contents.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                if !host.issues, let url = cli.tokenURL(tokenHost.isEmpty ? Self.defaultHost(host.id) : tokenHost) {
                    Button { NSWorkspace.shared.open(url) } label: {
                        HStack(spacing: 3) {
                            Text("Create a token").font(SFont.ui(12, .medium))
                            LucideIcon(name: "external-link", size: 11)
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(SettingsColors.strong(scheme))
                }
            }
            HStack(spacing: 8) {
                STextField(placeholder: "Host", text: $tokenHost, width: 160)
                    .accessibilityLabel("Host")
                SecureField("", text: $token, prompt: Text(saved ? "Saved" : "Token"))
                    .textFieldStyle(.plain)
                    .font(SFont.ui(13))
                    .padding(.horizontal, 8).frame(width: 200, height: 28)
                    .sField()
                    .accessibilityLabel("Token")
                SButton("Save", prominent: true) {
                    KeychainVault.save(key: vaultKey, value: token)
                    let value = token
                    token = ""
                    saved = true
                    if host.id == "linear" { Task { rejected = await Self.linearRejects(value) } }
                }
                .disabled(token.isEmpty)
                SButton("Remove") {
                    KeychainVault.save(key: vaultKey, value: "")
                    saved = false
                }
                .disabled(!saved)
            }
            Text(saved ? "Saved for \(tokenHost)." : "No token saved; the server uses \(cli.envVar) or the \(cli.name) login.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            if host.issues, saved { anotherAccount }
        }
        .onAppear { saved = !(KeychainVault.load(key: vaultKey) ?? "").isEmpty }
        .onChange(of: tokenHost) { _, _ in saved = !(KeychainVault.load(key: vaultKey) ?? "").isEmpty }
    }

    /// T3 IssueTrackerSettings `AddAccountRow` : un second espace de travail ou utilisateur, jeton au trousseau.
    @ViewBuilder private var anotherAccount: some View {
        ForEach(0..<extraAccounts, id: \.self) { i in
            HStack {
                Text("Account \(i + 2)").font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                SButton("Remove") {
                    // Décale les jetons suivants pour garder des index contigus.
                    for j in i..<(extraAccounts - 1) {
                        KeychainVault.save(key: "\(vaultKey).\(j + 2)", value: KeychainVault.load(key: "\(vaultKey).\(j + 3)") ?? "")
                    }
                    KeychainVault.save(key: "\(vaultKey).\(extraAccounts + 1)", value: "")
                    extraAccounts -= 1
                }
            }
        }
        if addingAccount {
            HStack(spacing: 8) {
                SecureField("", text: $extraToken, prompt: Text(host.name + " token"))
                    .textFieldStyle(.plain).font(SFont.ui(13))
                    .padding(.horizontal, 8).frame(width: 240, height: 28).sField()
                    .accessibilityLabel("\(host.name) token")
                SButton("Add account", prominent: true) {
                    KeychainVault.save(key: "\(vaultKey).\(extraAccounts + 2)", value: extraToken)
                    extraAccounts += 1
                    extraToken = ""
                    addingAccount = false
                }
                .disabled(extraToken.isEmpty)
                SButton("Cancel") { addingAccount = false; extraToken = "" }
            }
            Text("For the new \(host.name) account.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Another account").font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                    Text("Connect a second \(host.name) workspace or user.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                }
                Spacer()
                SButton("Add account", systemImage: "plus") { addingAccount = true }
            }
        }
    }

    /// Outil en ligne de commande de l'hébergeur (T3 `credentials` : cliName, loginCommand, tokenEnvVar, newTokenUrl).
    struct HostCLI {
        let name: String, login: String, envVar: String
        let tokenPath: String?
        func tokenURL(_ host: String) -> URL? { tokenPath.flatMap { URL(string: "https://\(host)\($0)") } }
    }

    private var cli: HostCLI {
        switch host.id {
        case "github": HostCLI(name: "gh", login: "gh auth login", envVar: "GH_TOKEN", tokenPath: "/settings/personal-access-tokens/new")
        case "gitlab": HostCLI(name: "glab", login: "glab auth login", envVar: "GITLAB_TOKEN", tokenPath: "/-/user_settings/personal_access_tokens")
        case "bitbucket": HostCLI(name: "bb", login: "bb auth login", envVar: "BITBUCKET_TOKEN", tokenPath: "/account/settings/app-passwords/new")
        case "azure": HostCLI(name: "az", login: "az login", envVar: "AZURE_DEVOPS_EXT_PAT", tokenPath: "/_usersSettings/tokens")
        case "gitcafe": HostCLI(name: "cafe", login: "cafe auth login", envVar: "GITCAFE_TOKEN", tokenPath: nil)
        case "forgejo": HostCLI(name: "fj", login: "fj auth add-token", envVar: "FORGEJO_TOKEN", tokenPath: "/user/settings/applications")
        case "origin": HostCLI(name: "origin", login: "origin auth login", envVar: "ORIGIN_TOKEN", tokenPath: nil)
        case "linear": HostCLI(name: "linear", login: "linear auth login", envVar: "LINEAR_API_KEY", tokenPath: "/settings/account/security")
        case "jira": HostCLI(name: "jira", login: "jira init", envVar: "JIRA_API_TOKEN", tokenPath: nil)
        default: HostCLI(name: host.id, login: "\(host.id) auth login", envVar: "TOKEN", tokenPath: nil)
        }
    }

    /// Vérifie une clé Linear (`viewer`) : 401/400 = refusée. Un échec réseau ne la marque pas refusée.
    static func linearRejects(_ key: String) async -> Bool {
        guard let url = URL(string: "https://api.linear.app/graphql") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"query":"{ viewer { id } }"}"#.utf8)
        guard let (_, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 401 || http.statusCode == 400
    }

    private var accountOptions: [(String, String)] {
        let first = accounts.first.map { hideAccounts ? "Hidden account" : $0 }
        var out: [(String, String)] = [("", first.map { "Active \(host.name) account (\($0))" } ?? "Active \(host.name) account")]
        for (i, a) in accounts.enumerated() { out.append((a, hideAccounts ? "Account \(i + 1)" : "Account \(i + 1) (\(a))")) }
        return out
    }
}
