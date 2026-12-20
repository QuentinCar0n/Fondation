import AppKit
import FondationKit
import SwiftUI

// Flux PR du thread, ouverts depuis le menu "Git action options" :
// - "Link pull request to thread" : recherche dans les PR du projet ("No pull request matches {query}."),
//   le lien est gardé sous la même clé que le panneau Pull request du thread (`fondation.linkedPRs.<thread>`) ;
// - "Checkout pull request" : numéro, `#n` ou URL, "Resolving pull request..." puis `gh pr checkout` par le démon ;
// - "Create PR" : `POST /api/projects/{pid}/prs` (titre et corps), l'URL rendue s'ouvre sur l'hôte.

/// Numéros de PR liés à la main à un thread (même clé que FondationKit `PullRequestsView`).
enum ThreadLinkedPullRequests {
    static func key(_ threadId: String) -> String { "fondation.linkedPRs.\(threadId)" }
    static func numbers(_ threadId: String) -> [UInt64] {
        (UserDefaults.standard.array(forKey: key(threadId)) as? [NSNumber])?.map(\.uint64Value) ?? []
    }
    static func set(_ threadId: String, _ numbers: [UInt64]) {
        UserDefaults.standard.set(numbers.map { NSNumber(value: $0) }, forKey: key(threadId))
    }
}

/// Numéro de PR lu dans une saisie : `42`, `#42` ou `https://host/owner/repo/pull/42`.
func w4ParsePullRequestReference(_ raw: String) -> UInt64? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let n = UInt64(s.hasPrefix("#") ? String(s.dropFirst()) : s) { return n }
    for marker in ["/pull/", "/merge_requests/", "/pullrequest/"] {
        if let r = s.range(of: marker) {
            return UInt64(s[r.upperBound...].prefix { $0.isNumber })
        }
    }
    return nil
}

/// `POST /api/projects/{pid}/prs` : crée la PR de la branche courante. Renvoie l'URL, ou l'erreur du démon.
/// `threadId` : la PR part du dossier de travail de ce fil (son worktree et sa branche).
func w4CreatePullRequest(base: URL, projectId: String, threadId: String?, title: String, body: String, baseRef: String?, draft: Bool) async -> Result<String, W4PullRequestError> {
    let url = FondationStoreViewModel.gitURL(baseURL: base, path: "api/projects/\(projectId)/prs", threadId: threadId)
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = 120
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var payload: [String: Any] = ["title": title, "body": body, "draft": draft]
    if let baseRef, !baseRef.isEmpty { payload["base"] = baseRef }
    req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
    guard let (data, resp) = try? await DaemonClient.shared.data(for: req) else {
        return .failure(W4PullRequestError(message: "The environment did not answer."))
    }
    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .failure(W4PullRequestError(message: text.isEmpty ? "HTTP \(status)" : text))
    }
    let prURL = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["url"] as? String ?? ""
    return .success(prURL.trimmingCharacters(in: .whitespacesAndNewlines))
}

struct W4PullRequestError: Error { let message: String }

/// Copie dans le presse-papiers ; faux si macOS refuse.
@discardableResult
func w4Copy(_ text: String) -> Bool {
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.setString(text, forType: .string)
}

// MARK: Recherche / lien / checkout

/// Feuille commune "Link pull request to thread" et "Checkout pull request".
struct W4PullRequestPickerSheet: View {
    enum Mode { case link, checkout }

    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let mode: Mode
    let projectId: String
    let threadId: String?
    let onClose: () -> Void

    @State private var query = ""
    @State private var prs: [PullRequestSummary]?
    @State private var loadError: String?
    @State private var resolving = false
    @State private var error: String?
    @State private var linked: Set<UInt64> = []

    private var title: String { mode == .link ? "Link pull request to thread" : "Checkout pull request" }

    private var matches: [PullRequestSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard let prs else { return [] }
        if q.isEmpty { return prs }
        if let n = w4ParsePullRequestReference(q) { return prs.filter { $0.number == n } }
        return prs.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.headRef.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                FIcon(name: .gitPullRequest, size: 16, color: FStyle.fgMuted(scheme))
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme))
            }
            TextField(mode == .link ? "Search pull requests" : "Pull request number or URL", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(mode == .link ? "Search pull requests" : "Pull request reference")
                .onSubmit { if mode == .checkout { resolveAndCheckout() } }
            if resolving {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Resolving pull request...").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                }
                .accessibilityElement(children: .combine)
            }
            Group {
                if let loadError {
                    Text("Pull requests could not be read for this project.").foregroundStyle(FStyle.stop)
                    Text(loadError).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(3)
                } else if prs == nil {
                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Loading pull requests").foregroundStyle(FStyle.textMuted(scheme)) }
                } else if matches.isEmpty {
                    let q = query.trimmingCharacters(in: .whitespaces)
                    Text(q.isEmpty ? "This project has no open pull requests." : "No pull request matches \(q).")
                        .foregroundStyle(FStyle.textMuted(scheme))
                }
            }
            .font(.system(size: 12))
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(matches) { p in row(p) }
                }
            }
            .frame(minHeight: 60, maxHeight: 260)
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(FStyle.stop).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button(mode == .link ? "Done" : "Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Spacer()
                if mode == .checkout {
                    Button("Check out") { resolveAndCheckout() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(resolving || w4ParsePullRequestReference(query) == nil && matches.count != 1)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .task { await load() }
    }

    private func row(_ p: PullRequestSummary) -> some View {
        let isLinked = linked.contains(p.number)
        return Button {
            if mode == .link { toggleLink(p) } else { query = "#\(p.number)"; resolveAndCheckout() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isLinked ? "link.circle.fill" : "arrow.triangle.pull")
                    .font(.system(size: 11)).foregroundStyle(p.isDraft ? FStyle.textMuted(scheme) : FStyle.done)
                Text("#\(p.number)").font(.system(size: 12, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme))
                Text(p.title).font(.system(size: 12.5)).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
                Spacer(minLength: 6)
                Text(p.headRef).font(.system(size: 11, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
            }
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(resolving)
        .accessibilityLabel(mode == .link ? (isLinked ? "Unlink #\(p.number) from thread" : "Link #\(p.number) to thread") : "Checkout #\(p.number)")
    }

    private func load() async {
        if let threadId { linked = Set(ThreadLinkedPullRequests.numbers(threadId)) }
        do {
            let all = try await store.fetchAllPullRequests(state: "open", limit: 100)
            if let e = all.errors.first(where: { $0.projectId == projectId }) { loadError = e.message; return }
            prs = all.items.filter { $0.projectId == projectId }.map(\.pr)
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func toggleLink(_ p: PullRequestSummary) {
        guard let threadId else { error = "Could not link the pull request"; return }
        var nums = ThreadLinkedPullRequests.numbers(threadId).filter { $0 != p.number }
        if !linked.contains(p.number) { nums.append(p.number) }
        ThreadLinkedPullRequests.set(threadId, nums)
        linked = Set(nums)
        error = nil
    }

    /// Résout la saisie (numéro, `#n`, URL, ou seul résultat de la recherche) puis lance `gh pr checkout`.
    private func resolveAndCheckout() {
        guard !resolving else { return }
        let n = w4ParsePullRequestReference(query) ?? (matches.count == 1 ? matches[0].number : nil)
        guard let n else { error = "Enter a pull request number or URL."; return }
        resolving = true
        error = nil
        Task {
            defer { resolving = false }
            do {
                // Lecture de la PR avant le checkout : elle doit exister dans ce projet.
                let _: PullRequestFullDetail = try await store.fetchPullRequestDetail(projectId: projectId, number: n)
                try await store.performForgeAction(projectId: projectId, number: n, .prCheckout, confirmed: true)
                await store.refreshGit(projectId: projectId)
                onClose()
            } catch {
                self.error = "Could not prepare the pull request checkout: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: Create PR

/// "Create PR" : titre (prérempli avec la branche), description, base, brouillon.
struct W4CreatePullRequestSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Bindable var store: FondationStoreViewModel
    let projectId: String
    let branch: String
    let onClose: () -> Void

    @State private var title = ""
    @State private var bodyText = ""
    @State private var baseRef = ""
    @State private var draft = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create PR").font(.system(size: 15, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme))
            HStack(spacing: 6) {
                FIcon(name: .branch, size: 14, color: FStyle.fgMuted(scheme))
                Text(branch).font(.system(size: 12.5, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
                Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(FStyle.textMuted(scheme))
                TextField("Default branch", text: $baseRef).textFieldStyle(.roundedBorder).frame(width: 160)
                    .accessibilityLabel("Base branch")
            }
            TextField("Title", text: $title).textFieldStyle(.roundedBorder).accessibilityLabel("Pull request title")
            TextEditor(text: $bodyText)
                .font(.system(size: 13)).scrollContentBackground(.hidden).padding(6)
                .frame(minHeight: 90, maxHeight: 180)
                .background(FStyle.composerBg(scheme))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.composerBorder(scheme), lineWidth: 1))
                .accessibilityLabel("Pull request description")
            Toggle("Draft pull request", isOn: $draft).toggleStyle(.checkbox).font(.system(size: 12.5))
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(FStyle.stop).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Create PR") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear { if title.isEmpty { title = branch.split(separator: "/").last.map { $0.replacingOccurrences(of: "-", with: " ").capitalized } ?? branch } }
    }

    private func create() {
        busy = true
        error = nil
        Task {
            let r = await w4CreatePullRequest(base: store.baseURL, projectId: projectId, threadId: store.gitScopeThreadId(projectId: projectId), title: title.trimmingCharacters(in: .whitespaces),
                                              body: bodyText, baseRef: baseRef.trimmingCharacters(in: .whitespaces), draft: draft)
            busy = false
            switch r {
            case .success(let url):
                if let u = URL(string: url), !url.isEmpty { openURL(u) }
                onClose()
            case .failure(let e):
                error = e.message
            }
        }
    }
}
