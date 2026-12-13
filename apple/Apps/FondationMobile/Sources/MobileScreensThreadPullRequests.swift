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
        var id: String { url.isEmpty ? "#\(number)" : url }
        var isOpen: Bool { pr == nil || pr?.state == "open" }
    }

    private(set) var lines: [Line] = []
    private(set) var loaded = false

    var openCount: Int { lines.filter(\.isOpen).count }
    var summary: String { "\(openCount) open · \(lines.count) linked" }

    private struct Link: Decodable { let thread_id: String; let url: String; let number: UInt64? }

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
                out.append(Line(number: n, url: l.url))
            }
        }
        let prs = (try? await store.fetchMobilePullRequests(state: "all", limit: 100))?.items ?? []
        let mine = prs.filter { thread == nil || $0.projectId == thread?.projectId }
        for i in out.indices { out[i].pr = mine.first { $0.number == out[i].number } }
        if let branch = thread?.branch, !branch.isEmpty {
            for pr in mine where pr.headBranch == branch && !out.contains(where: { $0.number == pr.number }) {
                out.append(Line(number: pr.number, url: pr.url, pr: pr))
            }
        }
        lines = out
        loaded = true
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
        guard let p = Self.parse(raw) else { return "Enter a pull request number or URL." }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/links"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["kind": "pr", "url": p.url])
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
            return "The pull request could not be linked. Try again."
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
                    Text("No linked pull requests.")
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
            .navigationTitle("Linked pull requests")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { linkInput = ""; linkError = nil; linking = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Link pull request")
                }
            }
            .alert("Link pull request", isPresented: $linking) {
                TextField("#123 or https://github.com/owner/repo/pull/123", text: $linkInput)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Link") {
                    Task { if let e = await model.link(store: store, threadId: threadId, raw: linkInput) { linkError = e; linking = true } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(linkError ?? "Enter a pull request number or URL.")
            }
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
                    Text(line.pr?.title ?? "Pull request #\(line.number)")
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
