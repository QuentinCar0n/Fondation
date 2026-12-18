import FondationKit
import SwiftUI

// Vague 3 de parité iOS (docs-spec/parity/ios.tsv) : écrans et aides ajoutés sans toucher aux gros fichiers.
// - « Set up Fondation Connect » (T3 ConnectOnboardingRouteScreen) : ouvert une fois après la connexion du
//   compte, liste les machines, « Refresh environments », « Don't show this again » mémorisé par compte.

// MARK: - Onboarding Fondation Connect

struct MobileConnectOnboardingSheet: View {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared
    @State private var refreshing = false
    @Environment(\.dismiss) private var dismiss

    static func optOutKey(_ userID: String) -> String { "fondation.mobile.connectOnboarding.optOut.\(userID)" }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    MobileAccountEnvironmentsSection(store: store)
                    if let id = account.profile?.id {
                        Button("Don't show this again") {
                            UserDefaults.standard.set(true, forKey: Self.optOutKey(id))
                            dismiss()
                        }
                        .font(.scaled(15, weight: .medium)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            .refreshable { await refresh() }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle("Set up Fondation Connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(refreshing)
                        .accessibilityLabel("Refresh environments")
                }
            }
        }
    }

    private func refresh() async {
        refreshing = true
        await account.reload()
        refreshing = false
    }
}

/// Ouvre l'onboarding quand le compte vient d'être approuvé pendant ce lancement (T3 : après la connexion).
struct MobileConnectOnboardingModifier: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .onChange(of: account.isApproved) { was, now in
                guard !was, now, let id = account.profile?.id,
                      !UserDefaults.standard.bool(forKey: MobileConnectOnboardingSheet.optOutKey(id)) else { return }
                showing = true
            }
            .sheet(isPresented: $showing) { MobileConnectOnboardingSheet(store: store) }
    }
}

extension View {
    func mobileConnectOnboarding(store: FondationStoreViewModel) -> some View { modifier(MobileConnectOnboardingModifier(store: store)) }
}

/// T3 SourceControlAppAccessNotice : l'app GitHub connectée n'est pas installée sur le propriétaire du
/// dépôt (GET /api/github-app/reach = not-covered), donc les requêtes passent par la connexion GitHub
/// personnelle et sa limite de débit plus basse.
struct MobilePRAppAccessNotice: View {
    @Bindable var store: FondationStoreViewModel
    let host: String
    let repository: String
    @State private var status: GitHubAppStatus?
    @State private var notCovered = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if notCovered, let s = status, let install = s.installUrl.flatMap(URL.init(string:)) {
                let owner = repository.split(separator: "/").first.map(String.init) ?? repository
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(s.appName) isn't installed on \(owner), so requests here use your own GitHub login and its lower rate limit.")
                        .font(.scaled(14)).foregroundStyle(T3M.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { openURL(install) } label: {
                        Text("Install on \(owner)").font(.scaled(14, weight: .bold)).foregroundStyle(T3M.fg)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(.isLink)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
            }
        }
        .task(id: repository) { await load() }
    }

    private func load() async {
        guard host.lowercased().contains("github"), !repository.isEmpty else { return }
        let base = store.baseURL
        guard let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/github-app")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let s = try? JSONDecoder().decode(GitHubAppStatus.self, from: d), s.signedIn else { return }
        var c = URLComponents(url: base.appendingPathComponent("api/github-app/reach"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "repository", value: repository)]
        guard let url = c?.url, let (rd, rr) = try? await DaemonClient.shared.data(from: url),
              (rr as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: rd) as? [String: Any] else { return }
        status = s
        notCovered = (obj["reach"] as? String) == "not-covered"
    }
}

/// T3 suggestAppAccessForRemote : après un clonage GitHub, propose d'installer l'app GitHub connectée
/// sur le propriétaire du dépôt quand elle ne l'atteint pas (GET /api/github-app/reach).
struct MobileAppAccessSuggestion: Identifiable, Equatable {
    let appName: String
    let owner: String
    let repository: String
    let installURL: URL
    var id: String { repository }

    /// `owner/name` d'une adresse GitHub (https, ssh ou owner/name), sinon nil.
    static func repository(fromRemote remote: String) -> String? {
        var r = remote.trimmingCharacters(in: .whitespaces)
        if r.hasSuffix(".git") { r.removeLast(4) }
        for prefix in ["https://github.com/", "http://github.com/", "git@github.com:", "ssh://git@github.com/", "github.com/"] where r.hasPrefix(prefix) {
            r.removeFirst(prefix.count)
            let parts = r.split(separator: "/")
            return parts.count >= 2 ? "\(parts[0])/\(parts[1])" : nil
        }
        return nil
    }

    static func check(_ base: URL, remote: String) async -> MobileAppAccessSuggestion? {
        guard let repo = repository(fromRemote: remote),
              let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/github-app")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let s = try? JSONDecoder().decode(GitHubAppStatus.self, from: d), s.signedIn,
              let install = s.installUrl.flatMap(URL.init(string:)) else { return nil }
        var c = URLComponents(url: base.appendingPathComponent("api/github-app/reach"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "repository", value: repo)]
        guard let url = c?.url, let (rd, rr) = try? await DaemonClient.shared.data(from: url),
              (rr as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: rd) as? [String: Any],
              (obj["reach"] as? String) == "not-covered" else { return nil }
        let owner = repo.split(separator: "/").first.map(String.init) ?? repo
        return MobileAppAccessSuggestion(appName: s.appName, owner: owner, repository: repo, installURL: install)
    }
}

extension View {
    /// Alerte « Give <app> access to <owner> » (Not now / Install).
    func mobileAppAccessSuggestion(_ item: Binding<MobileAppAccessSuggestion?>) -> some View {
        alert(item.wrappedValue.map { "Give \($0.appName) access to \($0.owner)" } ?? "",
              isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
              presenting: item.wrappedValue) { s in
            Button("Not now", role: .cancel) {}
            Button("Install") { UIApplication.shared.open(s.installURL) }
        } message: { s in
            Text("It isn't installed there, so GitHub requests for \(s.repository) use your own login and its lower rate limit.")
        }
    }
}

/// Suggestion en attente, montrée par l'écran racine une fois l'ajout de projet refermé.
@MainActor
@Observable
final class MobileAppAccessSuggestionCenter {
    static let shared = MobileAppAccessSuggestionCenter()
    var pending: MobileAppAccessSuggestion?
}

struct MobileAppAccessSuggestionHost: ViewModifier {
    @State private var center = MobileAppAccessSuggestionCenter.shared
    func body(content: Content) -> some View {
        content.mobileAppAccessSuggestion($center.pending)
    }
}
