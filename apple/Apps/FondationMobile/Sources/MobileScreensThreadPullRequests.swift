import FondationKit
import SwiftUI

// [ios-screens] T3 iOS ThreadPullRequestsSheet.tsx (route ThreadPullRequests, Stack.tsx:858) :
// feuille "Linked pull requests" d'un fil, en-tête "<n> open · <m> linked", lignes des PR liées
// (liens explicites /api/thread-links + PR de la branche du fil), "No linked pull requests." si vide,
// bouton "+" "Link pull request" (POST /api/threads/{id}/links). Ouverte depuis le menu Git du fil
// (ligne "Linked pull requests", sous-titre "<n> open · <m> linked", comme ThreadGitControls.tsx:336).

@MainActor @Observable
final class MobileScreensThreadPRModel {
    struct Line: Identifiable, Equatable {
        let number: UInt64
        let url: String
        var pr: MobilePullRequest?
        /// [threads-B] Linked explicitly (Unlink from thread) or found from the thread's branch (Dismiss from thread).
        var explicit = false
        var watching = false
        var id: String { url.isEmpty ? "#\(number)" : url }
        var isOpen: Bool { pr == nil || pr?.state == "open" }
    }

    private(set) var lines: [Line] = []
    private(set) var loaded = false

    var openCount: Int { lines.filter(\.isOpen).count }
    var summary: String { "\(openCount) open · \(lines.count) linked" }

    private struct Link: Decodable { let thread_id: String; let url: String; let number: UInt64?; let watching: Bool? }

    /// [threads-B] T3 changeRequestTermKind: GitLab says merge request, Gerrit change request.
    enum Term { case pull, merge, change }
    private(set) var term: Term = .pull
    static func term(remote: String) -> Term {
        let r = remote.lowercased()
        if r.contains("gitlab") { return .merge }
        if r.contains("gerrit") || r.contains("googlesource") { return .change }
        return .pull
    }
    var noun: String { switch term { case .pull: "pull request"; case .merge: "merge request"; case .change: "change request" } }
    var nounTitle: String { switch term { case .pull: "Pull request"; case .merge: "Merge request"; case .change: "Change request" } }
    var sheetTitle: String { "Linked \(noun)s" }
    var linkTitle: String { "Link \(noun)" }

    func load(store: FondationStoreViewModel, threadId: String) async {
        let thread = store.shell?.activeThreads.first { $0.id == threadId } ?? store.selectedThread
        var out: [Line] = []
        var comps = URLComponents(url: store.baseURL.appendingPathComponent("api/thread-links"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "kind", value: "pr")]
        if let url = comps?.url, let (data, resp) = try? await URLSession.shared.data(from: url),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let links = try? JSONDecoder().decode([Link].self, from: data) {
            for l in links where l.thread_id == threadId {
                guard let n = l.number, !out.contains(where: { $0.number == n }) else { continue }
                out.append(Line(number: n, url: l.url, explicit: true, watching: l.watching ?? false))
            }
        }
        let prs = (try? await store.fetchMobilePullRequests(state: "all", limit: 100))?.items ?? []
        let mine = prs.filter { thread == nil || $0.projectId == thread?.projectId }
        for i in out.indices { out[i].pr = mine.first { $0.number == out[i].number } }
        var dismissed: [String] = []
        if let (d, r) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/threads/\(threadId)/links/dismissed")),
           (r as? HTTPURLResponse)?.statusCode == 200 { dismissed = (try? JSONDecoder().decode([String].self, from: d)) ?? [] }
        // [wave19] T3 : une PR trouvée par la branche du fil peut aussi être suivie (Watch for changes).
        var watched: [String] = []
        if let (d, r) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/threads/\(threadId)/links/watched")),
           (r as? HTTPURLResponse)?.statusCode == 200 { watched = (try? JSONDecoder().decode([String].self, from: d)) ?? [] }
        if let branch = thread?.branch, !branch.isEmpty {
            for pr in mine where pr.headBranch == branch && !out.contains(where: { $0.number == pr.number }) && !dismissed.contains(pr.url) {
                out.append(Line(number: pr.number, url: pr.url, pr: pr, watching: watched.contains(pr.url)))
            }
        }
        lines = out
        if let pid = thread?.projectId,
           let (d, r) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/projects/\(pid)/clone-source")),
           (r as? HTTPURLResponse)?.statusCode == 200,
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            term = Self.term(remote: (o["remote_url"] as? String) ?? "")
        }
        loaded = true
    }

    /// [threads-B] Unlink / watch (T3 useLinkedPullRequestActions). nil on success, else the daemon's reason or "Try again.".
    func send(_ base: URL, _ path: String, method: String, body: [String: Any]) async -> String? {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 10
        guard let (d, r) = try? await URLSession.shared.data(for: req), let code = (r as? HTTPURLResponse)?.statusCode else { return "Try again." }
        if (200..<300).contains(code) { return nil }
        let t = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? "Try again." : t
    }

    /// "#12" ou une URL ".../pull/12" ; nil si rien ne ressemble à une PR.
    static func parse(_ raw: String) -> (number: UInt64, url: String)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let tail = s.split(whereSeparator: { $0 == "/" || $0 == "#" }).last.map(String.init) ?? s
        guard let n = UInt64(tail) else { return nil }
        return (n, s.hasPrefix("#") || UInt64(s) != nil ? "#\(n)" : s)
    }

    func link(store: FondationStoreViewModel, threadId: String, raw: String) async -> String? {
        guard let p = Self.parse(raw) else { return "Use a \(noun) URL, 123, or #123." }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/links"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["kind": "pr", "url": p.url])
        guard let (d, resp) = try? await URLSession.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return "Try again." }
        guard (200..<300).contains(code) else {
            let t = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? "Try again." : t
        }
        await load(store: store, threadId: threadId)
        return nil
    }
}

struct MobileScreensThreadPullRequestsSheet: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    @Environment(\.dismiss) private var dismiss
    @State private var model = MobileScreensThreadPRModel()
    @State private var linking = false
    @State private var linkInput = ""
    @State private var linkError: String?
    @State private var failure: (title: String, message: String)? // [threads-B]

    var body: some View {
        NavigationStack {
            List {
                if !model.lines.isEmpty {
                    Section {
                        ForEach(model.lines) { line in row(line) }
                    } header: {
                        Text(model.summary).font(.system(size: 12)).foregroundStyle(T3M.muted).textCase(nil)
                    }
                } else if model.loaded {
                    Text("No linked \(model.noun)s.")
                        .font(.system(size: 14)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity).padding(.top, 24)
                        .listRowBackground(Color.clear)
                } else {
                    ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle(model.sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { linkInput = ""; linkError = nil; linking = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel(model.linkTitle)
                }
            }
            .alert(model.linkTitle, isPresented: $linking) {
                TextField("\(model.nounTitle) URL or #42", text: $linkInput)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Link") {
                    Task { if let e = await model.link(store: store, threadId: threadId, raw: linkInput) { failure = ("Couldn't link this \(model.noun)", e) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Paste a \(model.noun) URL, or enter 123 / #123 for this thread's repository.")
            }
            .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failure?.message ?? "") }
        }
        .presentationDetents([.fraction(0.55), .large])
        .task { await model.load(store: store, threadId: threadId) }
    }

    private func row(_ line: MobileScreensThreadPRModel.Line) -> some View {
        Button {
            let pid = store.shell?.activeThreads.first { $0.id == threadId }?.projectId
            dismiss()
            NotificationCenter.default.post(name: .mobileOpenThreadPR, object: nil,
                                            userInfo: ["number": line.number, "projectId": pid as Any])
        } label: {
            HStack(spacing: 12) {
                T3Icon(name: .pullRequests, size: 18, color: line.pr?.state == "merged" ? T3.hex(0xA684FF) : line.isOpen ? T3M.emerald : T3M.muted, strokeScale: 0.9)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(line.pr?.title ?? "Waiting for host state") // [threads-B] T3 LinkedPullRequestList fallback
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(2)
                    Text(subtitle(line)).font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(T3M.card)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(model.nounTitle) \(line.number), \(line.pr?.title ?? "waiting for host state")") // [threads-B] T3 row label
        .contextMenu { menu(line) } // [threads-B] T3 useLinkedPullRequestActions menuActions
    }

    @ViewBuilder private func menu(_ line: MobileScreensThreadPRModel.Line) -> some View {
        let url = line.pr?.url ?? line.url
        Button { UIPasteboard.general.string = url } label: { Label("Copy link", systemImage: "link") }
        Button {
            if let u = URL(string: url), u.scheme != nil { UIApplication.shared.open(u) }
            else { failure = ("Unable to open \(model.term == .merge ? "MR" : model.term == .change ? "change request" : "PR")", "The \(model.noun) could not be opened.") }
        } label: { Label("Open in browser", systemImage: "safari") }
        if line.isOpen { // [wave19] T3 menuActions : liée à la main ou trouvée par la branche
            Button { act(line, "Couldn't change watching", "api/threads/\(threadId)/links/watch", "POST", ["url": line.url, "watching": !line.watching]) } label: {
                Label(line.watching ? "Stop watching" : "Watch for changes", systemImage: line.watching ? "eye.slash" : "eye")
            }
        }
        Button(role: .destructive) {
            act(line, "Couldn't unlink this \(model.noun)", "api/threads/\(threadId)/links", "DELETE", ["kind": "pr", "url": line.url])
        } label: { Label(line.explicit ? "Unlink from thread" : "Dismiss from thread", systemImage: "xmark") }
    }

    private func act(_ line: MobileScreensThreadPRModel.Line, _ title: String, _ path: String, _ method: String, _ body: [String: Any]) {
        Task {
            if let e = await model.send(store.baseURL, path, method: method, body: body) { failure = (title, e); return }
            await model.load(store: store, threadId: threadId)
        }
    }

    private func subtitle(_ line: MobileScreensThreadPRModel.Line) -> String {
        guard let pr = line.pr else { return "#\(line.number)" }
        let state = pr.isDraft && pr.state == "open" ? "Draft" : pr.state.capitalized
        return "\(pr.repository) #\(pr.number) · \(state)"
    }
}

/// Lignes liées par fil, chargées par l'écran du fil (MobileThreadGit) et lues par le menu Git.
@MainActor @Observable
final class MobileScreensThreadPRCache {
    static let shared = MobileScreensThreadPRCache()
    private(set) var models: [String: MobileScreensThreadPRModel] = [:]
    func load(store: FondationStoreViewModel, threadId: String) async {
        let m = models[threadId] ?? MobileScreensThreadPRModel()
        models[threadId] = m
        await m.load(store: store, threadId: threadId)
    }
}

/// Ligne du menu Git du fil (ThreadGitControls.tsx "git-linked-prs-all").
struct MobileScreensLinkedPRsMenuItem: View {
    var store: FondationStoreViewModel
    private let cache = MobileScreensThreadPRCache.shared

    var body: some View {
        if let tid = store.selectedThreadId, let m = cache.models[tid], !m.lines.isEmpty {
            Button { MobileScreens.push(.threadPullRequests(threadId: tid)) } label: {
                Label("Linked pull requests", systemImage: "square.stack")
                Text(m.summary)
            }
        }
    }
}
