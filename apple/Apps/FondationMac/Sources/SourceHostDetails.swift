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

    init(host: SourceHost, status: String, hideAccounts: Bool) {
        self.host = host
        self.status = status
        self.hideAccounts = hideAccounts
        _account = AppStorage(wrappedValue: "", "pref.sc.account.\(host.id)")
        _tokenHost = AppStorage(wrappedValue: Self.defaultHost(host.id), "pref.sc.tokenHost.\(host.id)")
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
            if !host.issues, !status.isEmpty {
                HStack {
                    Text("Account").font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                    Spacer()
                    SPicker(value: $account, options: accountOptions, width: 240, label: "\(host.name) account")
                }
            }
            if !host.issues, !status.isEmpty {
                HStack(spacing: 12) {
                    Rectangle().fill(SettingsColors.fieldBorder(scheme)).frame(height: 1)
                    Text("Or use your own credentials").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize()
                    Rectangle().fill(SettingsColors.fieldBorder(scheme)).frame(height: 1)
                }
            }
            Text("Create a token with read and write access to pull requests and contents.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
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
                    token = ""
                    saved = true
                }
                .disabled(token.isEmpty)
                SButton("Remove") {
                    KeychainVault.save(key: vaultKey, value: "")
                    saved = false
                }
                .disabled(!saved)
            }
        }
        .onAppear { saved = !(KeychainVault.load(key: vaultKey) ?? "").isEmpty }
        .onChange(of: tokenHost) { _, _ in saved = !(KeychainVault.load(key: vaultKey) ?? "").isEmpty }
    }

    private var accountOptions: [(String, String)] {
        let first = accounts.first.map { hideAccounts ? "Hidden account" : $0 }
        var out: [(String, String)] = [("", first.map { "Active \(host.name) account (\($0))" } ?? "Active \(host.name) account")]
        for (i, a) in accounts.enumerated() { out.append((a, hideAccounts ? "Account \(i + 1)" : "Account \(i + 1) (\(a))")) }
        return out
    }
}
