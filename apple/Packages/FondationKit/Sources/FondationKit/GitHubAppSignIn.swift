import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// App GitHub de Fondation.
// Le démon fait tout le flux par code d'appareil (routes /api/github-app, github_app.rs) : l'app
// affiche et copie le code, ouvre github.com/login/device, puis attend. La connexion se termine côté
// serveur même si l'app quitte. Aucun jeton ne transite par l'app.

public struct GitHubSignInPrompt: Decodable, Equatable, Sendable {
    public let userCode: String
    public let verificationUri: String
    public let expiresAt: Int64
}

public struct GitHubSignInFailure: Decodable, Equatable, Sendable {
    public let reason: String
    public let detail: String
}

public struct GitHubFallback: Decodable, Equatable, Sendable {
    public let kind: String
    public let detail: String
}

public struct GitHubAppStatus: Decodable, Equatable, Sendable {
    public let configured: Bool
    public let configSource: String?
    public let appName: String
    public let slug: String
    public let clientId: String
    public let host: String
    public let installUrl: String?
    public let revokeUrl: String
    public let verificationUri: String
    public let signedIn: Bool
    public let login: String?
    public let pending: GitHubSignInPrompt?
    public let lastFailure: GitHubSignInFailure?
    public let fallback: GitHubFallback?
}

/// État de la ligne « Sign in ».
@MainActor
@Observable
public final class GitHubAppModel {
    public var status: GitHubAppStatus?
    public var prompt: GitHubSignInPrompt?
    public var starting = false
    /// Titre et message d'une alerte (« Could not start the sign-in », « Sign-in did not finish »).
    public var alert: (title: String, message: String)?
    public var guide: String?
    @ObservationIgnored private var baseURL: URL?
    @ObservationIgnored private var waiter: Task<Void, Never>?

    public init() {}

    /// Libellé de droite de la ligne, fixe.
    public var rowValue: String {
        if status?.signedIn == true { return "Signed in" }
        if starting { return "Starting…" }
        if let prompt { return "Enter \(prompt.userCode)" }
        return "Sign in"
    }

    public var notConfiguredText: String { "GitHub App not configured" }

    public func load(_ base: URL) async {
        baseURL = base
        guard let s: GitHubAppStatus = await get("api/github-app") else { return }
        status = s
        if let p = s.pending, prompt == nil {
            // Une connexion lancée ailleurs (autre appareil, app relancée) : reprendre l'attente.
            prompt = p
            startWaiting()
        }
    }

    public func loadGuide() async {
        guard let base = baseURL,
              let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/github-app/guide")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return }
        guide = String(data: d, encoding: .utf8)
    }

    /// « Starting… », puis code affiché et copié, puis attente côté serveur.
    public func signIn() async {
        guard let base = baseURL, !starting, prompt == nil else { return }
        starting = true
        defer { starting = false }
        var req = URLRequest(url: base.appendingPathComponent("api/github-app/sign-in"), timeoutInterval: 30)
        req.httpMethod = "POST"
        guard let (d, r) = try? await DaemonClient.shared.data(for: req) else {
            alert = ("Could not start the sign-in", "The server could not be reached.")
            return
        }
        guard (r as? HTTPURLResponse)?.statusCode == 200, let p = try? JSONDecoder().decode(GitHubSignInPrompt.self, from: d) else {
            let f = try? JSONDecoder().decode(GitHubSignInFailure.self, from: d)
            alert = ("Could not start the sign-in", f?.detail ?? "The request failed.")
            return
        }
        prompt = p
        Self.copy(p.userCode)
        startWaiting()
    }

    private func startWaiting() {
        waiter?.cancel()
        waiter = Task { [weak self] in
            while let self, !Task.isCancelled, self.prompt != nil {
                guard let base = self.baseURL else { return }
                var req = URLRequest(url: base.appendingPathComponent("api/github-app/sign-in/wait"), timeoutInterval: 40)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data(#"{"timeoutSecs":25}"#.utf8)
                guard let (d, r) = try? await DaemonClient.shared.data(for: req) else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                if Task.isCancelled { return }
                let code = (r as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any], obj["status"] as? String == "pending" {
                    continue
                }
                self.prompt = nil
                if code != 200, let f = try? JSONDecoder().decode(GitHubSignInFailure.self, from: d), f.reason != "cancelled" {
                    self.alert = ("Sign-in did not finish", f.detail)
                }
                if let s: GitHubAppStatus = await self.get("api/github-app") { self.status = s }
                return
            }
        }
    }

    public func cancel() async {
        waiter?.cancel()
        prompt = nil
        if let s: GitHubAppStatus = await post("api/github-app/sign-in/cancel") { status = s }
    }

    public func signOut() async {
        if let s: GitHubAppStatus = await post("api/github-app/sign-out") { status = s }
    }

    /// Enregistre l'identifiant client, le slug et le nom (fichier github-app.json du démon).
    @discardableResult
    public func saveConfig(clientId: String, slug: String, appName: String) async -> String? {
        guard let base = baseURL else { return "The server could not be reached." }
        var req = URLRequest(url: base.appendingPathComponent("api/github-app/config"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["clientId": clientId, "slug": slug, "appName": appName])
        guard let (d, r) = try? await DaemonClient.shared.data(for: req) else { return "The server could not be reached." }
        if (r as? HTTPURLResponse)?.statusCode == 200, let s = try? JSONDecoder().decode(GitHubAppStatus.self, from: d) {
            status = s
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["error"] as? String ?? "The request failed."
    }

    public static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    private func get<T: Decodable>(_ path: String) async -> T? {
        guard let base = baseURL,
              let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent(path)),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    private func post<T: Decodable>(_ path: String) async -> T? {
        guard let base = baseURL else { return nil }
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
}

// MARK: - Vue partagée (Mac et iOS)

/// Carte « GitHub App » : état non configuré (lien vers le guide), code affiché et copié,
/// « Open github.com/login/device », progression, « Signed in », « Install on an organization »,
/// déconnexion. Surface Liquid Glass, couleurs des 3 thèmes via.*.
public struct GitHubAppSignInCard: View {
    @Bindable var model: GitHubAppModel
    let baseURL: URL
    let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pageInfoHosted) private var infoHosted
    @Environment(\.openURL) private var openURL
    @State private var configuring = false
    @State private var showGuide = false
    @State private var clientId = ""
    @State private var slug = ""
    @State private var appName = ""
    @State private var configError: String?

    public init(model: GitHubAppModel, baseURL: URL, compact: Bool = false) {
        self.model = model
        self.baseURL = baseURL
        self.compact = compact
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: compact ? 14 : 18, style: .continuous) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let s = model.status {
                if !s.configured {
                    notConfigured
                } else if s.signedIn {
                    signedIn(s)
                } else if let p = model.prompt {
                    codeView(p, s)
                } else {
                    signedOut(s)
                }
            } else {
                ProgressView().controlSize(.small)
            }
            if configuring { configForm }
        }
        .padding(compact ? 14 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .policySurface(shape, fallback: FStyle.cardBg(scheme), border: FStyle.cardBorder(scheme))
        .task { await model.load(baseURL) }
        .alert(model.alert?.title ?? "", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK", role: .cancel) { model.alert = nil }
        } message: { Text(model.alert?.message ?? "") }
        .sheet(isPresented: $showGuide) { guideSheet }
        .pageInfoNote(model.status?.appName ?? "GitHub App", infoHosted ? Self.why : nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("github-app-card")
    }

    private static let why = "A far higher API rate limit than a personal token or CLI login."

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(FStyle.fg(scheme))
            VStack(alignment: .leading, spacing: 2) {
                Text(model.status?.appName ?? "GitHub App").font(.system(size: 15, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme))
                if !infoHosted {
                    Text(Self.why)
                        .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Text(model.status?.configured == false ? "Not configured" : model.rowValue)
                .font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                .accessibilityIdentifier("github-app-row-value")
        }
    }

    private var notConfigured: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.notConfiguredText, systemImage: "exclamationmark.triangle")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.text(scheme))
            Text("Create the app on github.com, then paste its client ID, slug and name here. Until then, GitHub requests use \(fallbackText).")
                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                pill("Setup guide", icon: "book") { Task { await model.loadGuide(); showGuide = true } }
                pill(configuring ? "Close" : "Configure", icon: "slider.horizontal.3") { toggleConfig() }
            }
        }
    }

    private var fallbackText: String {
        switch model.status?.fallback?.kind {
        case "token": "the personal token (GH_TOKEN)"
        case "gh": "the GitHub CLI login"
        default: "no credential"
        }
    }

    private func signedOut(_ s: GitHubAppStatus) -> some View {
        HStack(spacing: 8) {
            pill(model.starting ? "Starting…" : "Sign in", icon: "person.badge.key", prominent: true) { Task { await model.signIn() } }
                .disabled(model.starting)
                .accessibilityIdentifier("github-app-sign-in")
            if model.starting { ProgressView().controlSize(.small) }
            Spacer()
            pill(configuring ? "Close" : "Configure", icon: "slider.horizontal.3") { toggleConfig() }
        }
    }

    private func codeView(_ p: GitHubSignInPrompt, _ s: GitHubAppStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(p.userCode)
                .font(.system(size: compact ? 26 : 30, weight: .semibold, design: .monospaced))
                .foregroundStyle(FStyle.textStrong(scheme))
                .textSelection(.enabled)
                .accessibilityIdentifier("github-app-user-code")
            Text("Enter this code on GitHub, then approve \(s.appName). It is copied. The server finishes signing in even if you leave the app.")
                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                pill("Copy code & open GitHub", icon: "arrow.up.right.square", prominent: true) {
                    GitHubAppModel.copy(p.userCode)
                    if let u = URL(string: p.verificationUri) { openURL(u) }
                }
                .accessibilityLabel("Open github.com/login/device")
                pill("Copy", icon: "doc.on.doc") { GitHubAppModel.copy(p.userCode) }
                Spacer()
                ProgressView().controlSize(.small).accessibilityLabel("Waiting for GitHub")
                pill("Cancel", icon: "xmark") { Task { await model.cancel() } }
            }
        }
    }

    private func signedIn(_ s: GitHubAppStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(s.login.map { "Signed in as \($0)" } ?? "Signed in", systemImage: "checkmark.circle.fill")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.text(scheme))
                .accessibilityLabel("Signed-in GitHub account")
                .accessibilityValue(s.login ?? "")
            Text("Signed in. GitHub requests use the app's higher rate limit, in repositories where the app is installed.")
                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if let u = s.installUrl.flatMap(URL.init(string:)) {
                    pill("Install on an organization", icon: "building.2") { openURL(u) }
                }
                // `revokeUrl` : autorisations de l'app sur github.com.
                if let u = URL(string: "https://github.com/settings/apps/authorizations") {
                    pill("Manage on GitHub", icon: "arrow.up.right.square") { openURL(u) }
                }
                Spacer()
                pill("Sign out", icon: "rectangle.portrait.and.arrow.right", destructive: true) { Task { await model.signOut() } }
            }
        }
    }

    private var configForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            field("Client ID", text: $clientId, prompt: "Iv23li…")
            field("Slug", text: $slug, prompt: "fondation-for-github")
            field("App name", text: $appName, prompt: "Fondation for GitHub")
            if let configError { Text(configError).font(.system(size: 12)).foregroundStyle(.red) }
            HStack {
                Spacer()
                pill("Save", icon: "checkmark", prominent: true) {
                    Task {
                        configError = await model.saveConfig(clientId: clientId, slug: slug, appName: appName)
                        if configError == nil { configuring = false }
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    private func toggleConfig() {
        if !configuring, let s = model.status {
            clientId = s.clientId
            slug = s.slug
            appName = s.configured ? s.appName : ""
        }
        configuring.toggle()
    }

    private func field(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
            TextField(label, text: text, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .font(.system(size: 13, design: label == "App name" ? .default : .monospaced))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(FStyle.codeBg(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
        }
    }

    private func pill(_ title: String, icon: String, prominent: Bool = false, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .foregroundStyle(destructive ? Color.red : (prominent ? FStyle.canvas(scheme) : FStyle.fg(scheme)))
                .background(prominent ? FStyle.fg(scheme) : FStyle.pill(scheme), in: Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var guideSheet: some View {
        NavigationStack {
            ScrollView {
                Text((try? AttributedString(markdown: model.guide ?? "", options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(model.guide ?? ""))
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .navigationTitle("GitHub App setup")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { showGuide = false } }
            }
        }
        .frame(minWidth: 520, minHeight: 520)
    }
}
