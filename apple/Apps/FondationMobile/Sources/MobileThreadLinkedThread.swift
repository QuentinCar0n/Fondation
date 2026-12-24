import FondationKit
import SwiftUI

// [ios-threads] `LinkedThreadSheet` (apps/mobile/src/features/threads/LinkedThreadSheet.tsx) : un fil d'un
// environnement lié, lu à travers le démon courant (GET /api/peers/{env}/threads/{id}, peer_threads.rs).
// - titre du fil, sinon "Thread on <label>" ; "Reading from <label>…" pendant la lecture ;
// - "Load earlier" (+ "Could not load earlier turns. Try again.") ; "Nothing in this thread yet." ;
// - carte d'échec (titres `linkedThreadFailure`) + "Try again", "Showing what was read before." si déjà lu ;
// - barre de composer en lecture seule : "Read-only", "On <label> via <via>" (+ " · Working"), "Connect to interact",
//   "Connecting to <label>...", "<label> is not reachable from this device".

struct MobileLinkedThreadTarget: Identifiable, Equatable {
    var id: String { "\(environmentId):\(threadId)" }
    let environmentId: String
    let threadId: String
    let title: String?
}

struct LinkedFailure: Error {
    let title: String
    let detail: String?
    let retryable: Bool
    init(_ t: (String, String?, Bool)) { title = t.0; detail = t.1; retryable = t.2 }
}

struct MobileLinkedThreadHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var target: MobileLinkedThreadTarget?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .timelineOpenLinkedThread)) { n in
                guard let env = n.userInfo?["environmentId"] as? String,
                      let tid = n.userInfo?["threadId"] as? String else { return }
                let t = n.userInfo?["title"] as? String
                target = MobileLinkedThreadTarget(environmentId: env, threadId: tid, title: (t?.isEmpty ?? true) ? nil : t)
            }
            .sheet(item: $target) { t in
                MobileLinkedThreadView(store: store, target: t)
            }
    }
}

struct MobileLinkedThreadView: View {
    @Bindable var store: FondationStoreViewModel
    let target: MobileLinkedThreadTarget
    @Environment(\.dismiss) private var dismiss
    @Environment(\.timelineReplyScale) private var replyScale
    @State private var page: TimelinePage?
    @State private var items: [TurnItem] = []
    @State private var failure: (title: String, detail: String?, retryable: Bool)?
    @State private var loadingEarlier = false
    @State private var earlierFailed = false
    @State private var connect: ConnectPhase = .idle
    @State private var expanded: Set<String> = []
    @State private var peerList: [PeerLink] = []
    @State private var hasEarlier = false

    enum ConnectPhase: Equatable { case idle, connecting, unreachable }

    private var peer: PeerLink? { (peerList.isEmpty ? store.peers : peerList).first { $0.environmentId == target.environmentId } }
    private var label: String { peer?.name ?? target.environmentId }
    private var via: String {
        let v = store.shell?.environment.name ?? ""
        return v.isEmpty ? "this environment" : v
    }
    private var working: Bool { page?.thread.runState.isWorking ?? false }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            content
                            Color.clear.frame(height: 1).id("end")
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                    }
                    .onChange(of: items.count) { old, _ in
                        if old == 0 { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                composer
            }
            .navigationTitle(page?.thread.title.isEmpty == false ? page!.thread.title : (target.title ?? "Chat on \(label)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
        .task { await load() }
    }

    @ViewBuilder private var content: some View {
        if page == nil {
            if let failure {
                failureCard(failure, stale: false)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading from \(label)…").font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.top, 24)
            }
        } else {
            if hasEarlier {
                VStack(spacing: 4) {
                    Button {
                        Task { await loadEarlier() }
                    } label: {
                        if loadingEarlier { ProgressView().controlSize(.small) } else { Text("Load earlier").font(.subheadline.weight(.medium)) }
                    }
                    .disabled(loadingEarlier)
                    if earlierFailed {
                        Text("Could not load earlier turns. Try again.")
                            .font(.caption).foregroundStyle(MStyle.danger)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            let shown = items.filter(Self.isReadingRow)
            if shown.isEmpty {
                Text("Nothing in this chat yet.").font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(shown) { item in row(item) }
            if let failure { failureCard(failure, stale: true) }
        }
    }

    /// Ne dessine que les lignes de lecture (messages, activités).
    static func isReadingRow(_ item: TurnItem) -> Bool {
        switch item.kind.type {
        case "user_message", "assistant_message": return !(item.kind.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case "command_execution", "file_change", "file_search", "web_search", "reasoning", "dynamic_tool", "mcp_tool_call", "media": return true
        default: return false
        }
    }

    /// The size of the messages of every other chat.
    private var messageSize: CGFloat { ReadingMetrics.mobileMessage * replyScale }

    @ViewBuilder private func row(_ item: TurnItem) -> some View {
        switch item.kind.type {
        case "user_message":
            HStack {
                Spacer(minLength: 40)
                Text(HealthSummaryAttachment.extract(item.kind.text ?? "").rest)
                    .textFont(messageSize)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.tertiarySystemFill)))
            }
        case "assistant_message":
            MarkdownView(item.kind.text ?? "", textSize: messageSize)
        default:
            let open = expanded.contains(item.id)
            Button {
                if open { expanded.remove(item.id) } else { expanded.insert(item.id) }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.summary(item))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(item.kind.status == "failed" ? MStyle.danger : Color.secondary)
                        .lineLimit(open ? nil : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if open, let body = Self.detail(item) {
                        Text(body)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(.secondarySystemFill)))
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
        }
    }

    static func summary(_ item: TurnItem) -> String {
        let k = item.kind
        switch k.type {
        case "command_execution": return "Ran \(k.command ?? "")"
        case "file_change": return "Edited \(k.path ?? "")"
        case "file_search": return "Searched \(k.query ?? "")"
        case "web_search": return "Searched the web for \(k.query ?? "")"
        case "reasoning": return "Thinking"
        case "media": return k.mediaLine ?? "Media"
        default: return k.name ?? k.title ?? k.type
        }
    }

    static func detail(_ item: TurnItem) -> String? {
        let k = item.kind
        switch k.type {
        case "command_execution": return k.command
        case "reasoning": return k.text
        default: return k.text ?? k.path ?? k.query
        }
    }

    private func failureCard(_ f: (title: String, detail: String?, retryable: Bool), stale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(f.title).font(.subheadline.weight(.medium))
            let detail = [f.detail, stale ? "Showing what was read before." : nil].compactMap { $0 }.joined(separator: " ")
            if !detail.isEmpty { Text(detail).font(.subheadline) }
            if f.retryable {
                Button("Try again") { Task { await load() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 6)
            }
        }
        .foregroundStyle(MStyle.danger)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(MStyle.danger.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(MStyle.danger.opacity(0.35)))
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch connect {
            case .connecting:
                Text("Connecting to \(label)...").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
            case .unreachable:
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(label) is not reachable from this device").font(.subheadline.weight(.medium))
                    Text("Join a network it is on, such as its Tailscale network, and try again. You can keep reading here.")
                        .font(.subheadline)
                }
                .foregroundStyle(MStyle.danger)
                .padding(.horizontal, 14).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16).fill(MStyle.danger.opacity(0.1)))
                .accessibilityElement(children: .combine)
            case .idle:
                EmptyView()
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Read-only").font(.subheadline.weight(.bold)).lineLimit(1)
                    Text(working ? "On \(label) via \(via) · Working" : "On \(label) via \(via)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button {
                    Task { await connectToPeer() }
                } label: {
                    if connect == .connecting { ProgressView().controlSize(.small) } else { Text("Connect to interact").font(.subheadline.weight(.semibold)) }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(connect == .connecting)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color(.secondarySystemBackground)))
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    // MARK: - Lecture

    private func url(before: UInt64?) -> URL {
        var c = URLComponents(url: store.baseURL.appendingPathComponent("api/peers/\(target.environmentId)/threads/\(target.threadId)"),
                              resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "limit", value: "40")] + (before.map { [URLQueryItem(name: "before_ordinal", value: "\($0)")] } ?? [])
        return c.url!
    }

    private func fetch(before: UInt64?) async -> Result<TimelinePage, LinkedFailure> {
        guard let (data, resp) = try? await DaemonClient.shared.data(from: url(before: before)),
              let http = resp as? HTTPURLResponse else {
            return .failure(LinkedFailure(("Could not read this chat through \(via)", "\(via) may need an update before it can read linked chats.", true)))
        }
        if http.statusCode == 200, let p = try? JSONDecoder().decode(TimelinePage.self, from: data) { return .success(p) }
        let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        switch code {
        case "not_linked":
            return .failure(LinkedFailure(("\(via) is no longer linked to \(label)", "Link it again in \(via)'s Settings → Connections to read its chats from here.", false)))
        case "thread_not_found":
            return .failure(LinkedFailure(("This chat is no longer on \(label)", "It may have been deleted there.", true)))
        default:
            return .failure(LinkedFailure(("\(label) is not answering \(via)", nil, true)))
        }
    }

    private func load() async {
        if let (d, _) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/peers")),
           let list = try? JSONDecoder().decode([PeerLink].self, from: d) {
            peerList = list
        }
        switch await fetch(before: nil) {
        case .success(let p):
            page = p
            items = p.items
            hasEarlier = p.hasEarlier
            failure = nil
        case .failure(let f):
            failure = (f.title, f.detail, f.retryable)
        }
    }

    private func loadEarlier() async {
        guard let first = items.first else { return }
        loadingEarlier = true
        earlierFailed = false
        defer { loadingEarlier = false }
        if ProcessInfo.processInfo.environment["FONDATION_LINKED_EARLIER_FAIL"] == "1" {
            try? await Task.sleep(for: .milliseconds(400))
            earlierFailed = true
            return
        }
        switch await fetch(before: first.ordinal) {
        case .success(let p):
            let known = Set(items.map(\.id))
            items = p.items.filter { !known.contains($0.id) } + items
            hasEarlier = p.hasEarlier
        case .failure:
            earlierFailed = true
        }
    }

    /// `useConnectLinkedEnvironment` : joint la machine depuis l'appareil ; sinon "not reachable".
    private func connectToPeer() async {
        connect = .connecting
        guard let endpoint = peer?.endpoint, let base = URL(string: endpoint),
              base.scheme == "http" || base.scheme == "https" else {
            try? await Task.sleep(for: .milliseconds(600))
            connect = .unreachable
            return
        }
        var req = URLRequest(url: base.appendingPathComponent("api/providers"))
        req.timeoutInterval = 4
        if let (_, resp) = try? await DaemonClient.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 {
            connect = .idle
            MobileEnvironmentStore.shared.add(url: base.absoluteString, label: label)
            dismiss()
        } else {
            connect = .unreachable
        }
    }
}
