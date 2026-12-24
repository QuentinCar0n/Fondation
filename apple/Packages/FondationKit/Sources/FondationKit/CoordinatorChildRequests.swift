import SwiftUI
import FondationWidgetCore

// Coordinator chats, issue #12: the questions and approvals of a chat's sub-agents, answered in
// the chat above its composer. Shared by the iPhone and iPad list (MobileThreadAChildApprovals)
// and the Mac one below. The Mac's "Subagent waiting" banner stays for what is not shown here.

/// One open request of a sub-agent (`GET /api/threads/{id}/child-requests`).
struct ChildRequestEntry: Decodable, Identifiable, Equatable {
    let threadId: String
    let title: String
    let item: TurnItem
    var id: String { "\(threadId)|\(item.kind.requestId ?? item.id)" }
    enum CodingKeys: String, CodingKey { case threadId = "thread_id", title, item }
}

@MainActor
enum ChildRequestsAPI {
    /// Approvals and questions of the sub-agents of `threadId`; an older daemon gives
    /// approvals only. `nil` when the daemon cannot be read.
    static func inline(_ store: FondationStoreViewModel, threadId: String) async -> [ChildRequestEntry]? {
        var list = await fetch(store, threadId, "child-requests")
        if list == nil { list = await fetch(store, threadId, "child-approvals") }
        return list?.filter { ChildQuestion.of($0.item) != nil || $0.item.kind.type == "approval_request" }
    }

    private static func fetch(_ store: FondationStoreViewModel, _ threadId: String, _ path: String) async -> [ChildRequestEntry]? {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/\(path)")
        guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode([ChildRequestEntry].self, from: data)
    }

    /// Answers a sub-agent's approval. `nil` when it went through, else the daemon's words.
    static func approve(_ store: FondationStoreViewModel, entry: ChildRequestEntry, requestId: String, decision: String) async -> String? {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(entry.threadId)/child-approvals/\(requestId)"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["decision": decision])
        let result = try? await DaemonClient.shared.data(for: req)
        let code = (result?.1 as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) { return nil }
        let text = result.flatMap { String(data: $0.0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Failed to submit approval decision." : text
    }
}

/// Sub-agents whose requests show inline, by parent chat: the Mac banner and the pill of the iPhone and
/// iPad leave them out.
@MainActor @Observable
public final class ChildRequestsInline {
    public static let shared = ChildRequestsInline()
    public private(set) var shown: [String: Set<String>] = [:]
    func set(_ parent: String, _ children: Set<String>) {
        if shown[parent] != children { shown[parent] = children }
    }
    /// `seen`: the requests whose card is on screen now. A sub-agent counts as shown when none of its
    /// requests is out of sight, so the pill still tells of a card that is scrolled away or folded.
    func set(_ parent: String, _ requests: [(id: String, child: String)], seen: Set<String>) {
        let hidden = Set(requests.filter { !seen.contains($0.id) }.map(\.child))
        set(parent, Set(requests.map(\.child)).subtracting(hidden))
    }
    /// Half of a card is on screen, or as much of a tall one as a person needs to know it is there.
    nonisolated static func isSeen(height: CGFloat, visible: CGFloat) -> Bool {
        height > 0 && visible >= min(height / 2, 120)
    }
    /// `child` has a request answered inline in `parent`.
    public func isShown(_ child: String, in parent: String) -> Bool { shown[parent]?.contains(child) == true }
}

/// The surface of both lists: the opaque one of the approval card. The list floats over the chat on
/// the iPhone and iPad, and rows that scroll stay inside its corners.
struct ChildRequestsSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: ApprovalMetrics.radius, style: .continuous))
            .modifier(ApprovalCardSurface(padding: 0))
    }
}

#if os(macOS)
/// The Mac list: above the composer, at most 320 pt, scrolling past that.
public struct MacChildRequestsInline: View {
    let store: FondationStoreViewModel
    let threadId: String
    @State private var entries: [ChildRequestEntry] = []
    @State private var contentHeight: CGFloat = 1

    public init(store: FondationStoreViewModel, threadId: String) {
        self.store = store
        self.threadId = threadId
    }

    public var body: some View {
        // The main chat (#28) answers for every chat, read again on events.
        if threadId == MainChat.threadId, MainChatCenter.shared.isOn { MainChatComposerStack(store: store) } else { list }
    }

    private var list: some View {
        VStack(spacing: 0) {
            if !entries.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(entries) { entry in
                            if entry.item.kind.type == "user_input_request" {
                                ChildQuestionView(store: store, entry: entry) { await refresh() }
                            } else {
                                MacChildApprovalRow(store: store, entry: entry) { await refresh() }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: max(1, min(contentHeight, 320)))
                .modifier(ChildRequestsSurface())
            }
        }
        .task(id: threadId) {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onDisappear { ChildRequestsInline.shared.set(threadId, []) }
    }

    private func refresh() async {
        guard let list = await ChildRequestsAPI.inline(store, threadId: threadId) else { return }
        if list != entries { entries = list }
        ChildRequestsInline.shared.set(threadId, Set(list.map(\.threadId)))
    }
}

private struct MacChildApprovalRow: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let entry: ChildRequestEntry
    let onDone: () async -> Void
    @State private var responding = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Approval from \(AgentRunText.cleanTitle(entry.title, role: nil))")
                .textFont(13, weight: .semibold)
                .foregroundStyle(FStyle.fg(scheme))
            ApprovalCard(
                subject: .command,
                requestId: entry.item.kind.requestId,
                message: entry.item.kind.title ?? "Approval",
                command: entry.item.kind.command,
                disabled: responding || entry.item.kind.requestId == nil,
                allowsNote: false
            ) { answer in
                guard let rid = entry.item.kind.requestId, !responding else { return }
                responding = true
                error = nil
                Task {
                    error = await ChildRequestsAPI.approve(store, entry: entry, requestId: rid, decision: answer.scope.childDecision)
                    if error == nil { await onDone() }
                    responding = false
                }
            }
            if let error {
                Text(error).textFont(13).foregroundStyle(FStyle.stop)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .e2eMarker("fd.child.approval", value: entry.item.kind.requestId ?? "")
    }
}
#endif
