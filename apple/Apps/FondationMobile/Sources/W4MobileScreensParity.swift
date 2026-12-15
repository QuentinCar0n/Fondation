import FondationKit
import SwiftUI
import UIKit

// Vague 4E de parité iOS (docs-spec/parity/ios.tsv) : écrans et retours visuels qui manquaient.
// - Browser : écran « Browser » sans environnement (T3 BrowserUnavailableScreen), alerte « Downloaded <nom> »
//   avec « Not now » / « Save or share » quand la page du navigateur télécharge un fichier
//   (T3 PreviewStreamWebView offerDownload).

// MARK: - Browser

/// T3 BrowserUnavailableScreen : en-tête « Browser » et bouton de fermeture, rien d'autre.
struct W4BrowserUnavailable: View {
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Browser").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close browser")
            }
            .padding(.horizontal, 16).padding(.top, 8)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3M.screen.ignoresSafeArea())
    }
}

/// T3 offerDownload : le fichier téléchargé par la page est proposé au partage.
struct W4BrowserDownloadOffer: ViewModifier {
    let remote: PreviewStreamRemote
    @State private var offered: W4Download?
    @State private var share: MobileShareItem?
    @State private var failed: String?

    struct W4Download: Equatable { let name: String; let url: URL }

    func body(content: Content) -> some View {
        content
            .onChange(of: remote.client?.lastDownload?.url) { _, url in
                guard let url, let name = remote.client?.lastDownload?.name else { return }
                offered = W4Download(name: name, url: url)
            }
            .alert(offered.map { "Downloaded \($0.name)" } ?? "",
                   isPresented: Binding(get: { offered != nil }, set: { if !$0 { offered = nil } })) {
                Button("Not now", role: .cancel) { offered = nil }
                Button("Save or share") {
                    guard let d = offered else { return }
                    offered = nil
                    Task { await save(d) }
                }
            }
            .alert("Could not save the download", isPresented: Binding(get: { failed != nil }, set: { if !$0 { failed = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failed ?? "") }
            .sheet(item: $share) { s in MobileFilesShareSheet(items: [s.url]).presentationDetents([.medium, .large]) }
    }

    private func save(_ d: W4Download) async {
        do {
            let (tmp, resp) = try await URLSession.shared.download(from: d.url)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                failed = "The server answered \(http.statusCode)."
                return
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(d.name.isEmpty ? "download" : d.name)
            try FileManager.default.moveItem(at: tmp, to: dest)
            share = MobileShareItem(url: dest)
        } catch {
            failed = error.localizedDescription
        }
    }
}

// MARK: - Timeline

/// T3 EnrichedMarkdownText onCopyThought : appui long sur une réflexion de l'agent, « Copy thought ».
struct W4CopyThought: ViewModifier {
    let item: TurnItem

    func body(content: Content) -> some View {
        if item.kind.type == "reasoning", let text = item.kind.text, !text.isEmpty {
            content.contextMenu {
                Button {
                    MobileCopy.copy(text, failureTitle: "Failed to copy thought", retry: "Try copying this thought again.")
                } label: { Label("Copy thought", systemImage: "doc.on.doc") }
            }
        } else {
            content
        }
    }
}

// MARK: - Issues

/// T3 IssueRouteScreen link.closesIssue : la PR liée ferme l'issue (Closes / Fixes / Resolves #N).
enum W4IssueLinks {
    static let closesWord = "closes"

    static func closes(title: String, number: UInt64) -> Bool {
        let pattern = "\\b(close[sd]?|fix(e[sd])?|resolve[sd]?)\\s*:?\\s+#\(number)\\b"
        return title.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

// MARK: - Files

/// Images d'un fichier Markdown (`![texte](chemin)`), montrées comme liens vers le fichier (T3 FileMarkdownPreview).
enum W4MarkdownImages {
    struct Link: Hashable { let name: String; let href: String }
    private static let pattern = #"!\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)"#

    static func links(in text: String) -> [Link] {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return rx.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            let alt = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let href = ns.substring(with: m.range(at: 2))
            return Link(name: alt.isEmpty ? ((href as NSString).lastPathComponent.isEmpty ? "Open file" : (href as NSString).lastPathComponent) : alt, href: href)
        }
    }

    /// `![texte](chemin)` devient `[texte](chemin)` : le texte s'affiche et ouvre le fichier.
    static func asLinks(_ text: String) -> String {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return text }
        var out = text
        for m in rx.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).reversed() {
            let ns = out as NSString
            let alt = (text as NSString).substring(with: m.range(at: 1))
            let href = (text as NSString).substring(with: m.range(at: 2))
            let name = alt.isEmpty ? (href as NSString).lastPathComponent : alt
            out = ns.replacingCharacters(in: m.range, with: "[\(name)](\(href))")
        }
        return out
    }
}

/// Actions VoiceOver « Open <nom> » pour chaque image du Markdown.
struct W4MarkdownImageActions: ViewModifier {
    let images: [W4MarkdownImages.Link]
    let open: (String) -> Void

    func body(content: Content) -> some View {
        images.reduce(AnyView(content)) { view, link in
            AnyView(view.accessibilityAction(named: Text("Open \(link.name)")) { open(link.href) })
        }
    }
}

/// T3 WorkspaceFilePreviewError / FilePreviewSession : textes de l'aperçu d'un fichier indisponible.
enum W4FilePreview {
    /// Nom de repli d'un environnement sans nom connu.
    static let fallbackEnvironment = "Environment"

    /// T3 assetNotFound : le chemin vérifié par le serveur, sinon le message de reconnexion.
    static func notFound(path: String?) -> String {
        guard let path, !path.isEmpty else { return "Reconnect to this environment and try again. The file may have been moved or deleted." }
        return "The file was not found at \(path)."
    }
}

// MARK: - Pull requests

enum W4PullRequests {
    /// T3 changeRequestTermKind « other » : les fournisseurs de Fondation parlent de pull request.
    static let term = "pull request"
    /// Réponse d'un fournisseur sans la fonction demandée (501 ou message « not supported »).
    static func isUnsupported(_ message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("501") || m.contains("not supported") || m.contains("unsupported") || m.contains("not implemented")
    }
}

// MARK: - Pull request du fil

/// T3 ThreadPrBadge (thread-pr-presentation resolveThreadPrBadgeAction) : une PR liée s'ouvre (« Open <PR> »),
/// plusieurs se listent (« Show <PRs> »).
struct W4ThreadPRBadge: View {
    let store: FondationStoreViewModel
    let threadId: String
    let projectId: String
    private let cache = MobileScreensThreadPRCache.shared

    var body: some View {
        if let m = cache.models[threadId], let first = m.lines.first {
            let single = m.lines.count == 1
            let label = single
                ? "Pull request \(first.number)\(first.pr.map { ", \($0.state == "open" && $0.isDraft ? "draft" : $0.state)" } ?? "")"
                : "\(m.lines.count) pull requests, \(m.openCount) open"
            HStack {
                Spacer()
                Button {
                    if single {
                        NotificationCenter.default.post(name: .mobileOpenThreadPR, object: nil,
                                                        userInfo: ["number": first.number, "projectId": projectId])
                    } else {
                        MobileScreens.push(.threadPullRequests(threadId: threadId))
                    }
                } label: {
                    HStack(spacing: 5) {
                        T3Icon(name: .pullRequests, size: 13, color: first.isOpen ? T3M.emerald : T3M.muted, strokeScale: 0.9)
                        Text(single ? "#\(first.number)" : "\(m.lines.count) PRs").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(T3M.fg).monospacedDigit()
                    }
                    .padding(.horizontal, 10).frame(height: 26)
                    .background(T3M.groupedCard, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(single ? "Open \(label)" : "Show \(label)")
            }
        }
    }
}

// MARK: - Liste des fils

/// T3 ThreadListShowMore : « Show N more », lu « Show N more settled threads » par VoiceOver.
struct W4SettledShowMore: View {
    static let initial = 10
    static let page = 25
    let hidden: Int
    let onPress: () -> Void

    static func accessibilityText(_ hidden: Int) -> String {
        let n = min(hidden, page)
        return n == 1 ? "Show 1 more settled thread" : "Show \(n) more settled threads"
    }

    var body: some View {
        Button(action: onPress) {
            HStack(spacing: 10) {
                Image(systemName: "chevron.down").font(.system(size: 14)).foregroundStyle(T3M.muted)
                Text("Show \(min(hidden, Self.page)) more").font(.system(size: 15)).foregroundStyle(T3M.muted)
                Spacer()
            }
            .padding(.horizontal, 20).frame(minHeight: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets()).listRowBackground(T3M.screen).listRowSeparator(.hidden)
        .accessibilityLabel(Self.accessibilityText(hidden))
    }
}

// MARK: - Composer

/// T3 ThreadComposer showResumeAction : bouton lecture « Resume thread » quand la file attend sans tour actif.
struct W4ResumeThreadButton: View {
    let store: FondationStoreViewModel
    let threadId: String
    @State private var resuming = false
    @State private var failure: String?

    var body: some View {
        Button {
            guard !resuming else { return }
            resuming = true
            Task {
                failure = await store.resumeTurnQueue(threadId: threadId)
                resuming = false
                await store.refreshShell()
            }
        } label: {
            Group {
                if resuming { ProgressView().controlSize(.small).tint(.white) }
                else { Image(systemName: "play.fill").font(.system(size: 14, weight: .bold)).foregroundStyle(.white) }
            }
            .frame(width: 36, height: 36)
            .background(T3M.primary, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(resuming)
        .accessibilityLabel("Resume thread")
        .alert("Could not resume queue", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }
}

// MARK: - Environnements

/// T3 EnvironmentMachineSymbol : type de machine déduit du descripteur de fondationd (système, nom d'hôte, veille).
enum W4MachineKind {
    case server, cloud, linux, desktop, laptop, macMini, macStudio

    static func of(_ env: EnvironmentDescriptor?) -> W4MachineKind {
        guard let env else { return .desktop }
        let host = env.hostname.lowercased(), os = env.os.lowercased()
        if host.contains("cloud") || host.contains("vps") || host.contains("ec2") || host.contains("droplet") { return .cloud }
        if os.contains("linux") { return env.alwaysOn ? .server : .linux }
        if host.contains("mini") { return .macMini }
        if host.contains("studio") { return .macStudio }
        if host.contains("macbook") || host.contains("laptop") { return .laptop }
        return env.alwaysOn ? .server : .desktop
    }

    var label: String {
        switch self {
        case .server: "Server"
        case .cloud: "Cloud VM"
        case .linux: "Linux/WSL"
        case .desktop: "Desktop"
        case .laptop: "Laptop"
        case .macMini: "Mini PC"
        case .macStudio: "Workstation"
        }
    }

    var symbol: String {
        switch self {
        case .server: "server.rack"
        case .cloud: "cloud"
        case .linux: "terminal"
        case .desktop: "desktopcomputer"
        case .laptop: "laptopcomputer"
        case .macMini: "macmini"
        case .macStudio: "macstudio"
        }
    }
}

enum W4Routes {
    static let refusedHint = "The host refused this device's sign-in. Pair this address again with Add route."

    /// Réponse 401 / 403 de l'hôte : l'appareil n'est plus autorisé sur cette adresse.
    static func isRefusal(_ error: String?) -> Bool {
        guard let e = error?.lowercased() else { return false }
        return e.contains("401") || e.contains("403") || e.contains("unauthorized") || e.contains("forbidden")
    }
}

enum W4Connect {
    /// Nom du service de compte (T3 « T3 Connect »).
    static let product = "Fondation Connect"
}

// MARK: - Projets

enum W4AddProject {
    static let githubLabel = "GitHub"

    /// POST /api/projects/<id>/git/publish (git_actions.rs) : `gh repo create <nom> --private --push`.
    /// Rend le message de l'hôte en cas d'échec, nil si le dépôt est créé.
    static func publish(_ base: URL, projectId: String, name: String) async -> String? {
        var req = URLRequest(url: base.appendingPathComponent("api/projects/\(projectId)/git/publish"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["provider": "github", "name": name, "public": false, "repository": ""])
        req.timeoutInterval = 120
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return "The environment did not answer." }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) { return nil }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "HTTP \(code)" : text
    }
}

// MARK: - Liens de prompt

extension Notification.Name {
    /// userInfo : `text`, `notice` (facultatif). Le brouillon ouvert reçoit le prompt d'un lien.
    static let w4PromptLinkApply = Notification.Name("fondation.mobile.promptLink.apply")
}

/// T3 features/prompt-links : `fondation://new?prompt=<texte>&repo=<owner/name>&pr=<n>` ouvre un brouillon
/// prérempli, jamais envoyé seul. Dépôt absent : « You don't have <dépôt> » (Cancel, Use without project, Clone).
@MainActor
enum W4PromptLinks {
    struct Request { let prompt: String; let repository: String?; let pullRequest: UInt64? }

    static func parse(_ url: URL) -> Request? {
        guard url.scheme == "fondation", url.host == "new" || url.host == "prompt" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let repo = value("repo").flatMap { $0.isEmpty ? nil : $0 }
        return Request(prompt: value("prompt") ?? "", repository: repo, pullRequest: value("pr").flatMap { UInt64($0) })
    }

    /// Ouvre le lien : projet trouvé par son remote, sinon l'alerte du dépôt manquant.
    /// `openDraft(projectId)` pousse le brouillon ; le texte arrive ensuite par `.w4PromptLinkApply`.
    static func open(_ r: Request, store: FondationStoreViewModel, openDraft: @escaping (String?) -> Void, clone: @escaping () -> Void) async {
        var projectId: String?
        if let repo = r.repository {
            projectId = await project(for: repo, store: store)
            guard projectId != nil else {
                missing(repo: repo, request: r, openDraft: openDraft, clone: clone)
                return
            }
        }
        var lines = ["This prompt came from a link. Read it before you send."]
        if let n = r.pullRequest, let pid = projectId,
           (try? await store.fetchMobilePullRequestDetail(projectId: pid, number: n)) == nil {
            lines.append("Pull request #\(n) could not be loaded, so this task starts from your default branch.")
        }
        deliver(r.prompt, notice: lines.joined(separator: "\n\n"), projectId: projectId, openDraft: openDraft)
    }

    private static func deliver(_ text: String, notice: String, projectId: String?, openDraft: @escaping (String?) -> Void) {
        openDraft(projectId)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            NotificationCenter.default.post(name: .w4PromptLinkApply, object: nil, userInfo: ["text": text, "notice": notice])
        }
    }

    private static func missing(repo: String, request r: Request, openDraft: @escaping (String?) -> Void, clone: @escaping () -> Void) {
        let alert = UIAlertController(title: "You don't have \(repo)", message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if !r.prompt.isEmpty {
            alert.addAction(UIAlertAction(title: "Use without project", style: .default) { _ in
                deliver(r.prompt, notice: "This prompt came from a link. Read it before you send.", projectId: nil, openDraft: openDraft)
            })
        }
        alert.addAction(UIAlertAction(title: "Clone", style: .default) { _ in clone() })
        present(alert)
    }

    static func present(_ alert: UIAlertController) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(alert, animated: true)
    }

    /// Projet dont le remote origin finit par `owner/name` (GET /api/projects/<id>/clone-source).
    private static func project(for repo: String, store: FondationStoreViewModel) async -> String? {
        let want = repo.lowercased().replacingOccurrences(of: ".git", with: "")
        for p in store.shell?.projects ?? [] {
            var c = URLComponents(url: store.baseURL.appendingPathComponent("api/projects/\(p.id)/clone-source"), resolvingAgainstBaseURL: false)
            c?.queryItems = [URLQueryItem(name: "query", value: "\u{1}")]
            guard let url = c?.url, let (d, resp) = try? await URLSession.shared.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let remote = (o["remote_url"] as? String)?.lowercased(), !remote.isEmpty else { continue }
            let path = remote.replacingOccurrences(of: ".git", with: "").replacingOccurrences(of: ":", with: "/")
            if path.hasSuffix("/" + want) || path == want { return p.id }
        }
        return nil
    }
}

/// T3 projectThreadStartTurn : titre du nouveau fil, « N attachments » quand le message n'a pas de texte.
enum W4ThreadTitle {
    static func title(text: String, attachments: Int) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty || attachments == 0 { return String(text.prefix(60)) }
        return attachments == 1 ? "1 attachment" : "\(attachments) attachments"
    }
}
