import SwiftUI
import FondationWidgetCore

// Coordinator chats, issue #12: the questions and approvals of a chat's sub-agents, answered in
// the chat above its composer, one at a time (ChildRequestQueue). The same card on the Mac, the iPhone
// and the iPad. The Mac's "Subagent waiting" banner stays for what is not shown here.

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
        var answer = await fetch(store, threadId, "child-requests")
        // Only a daemon that does not know the route: after a cut, a list without the questions would take
        // the one on screen away.
        if asksOlderRoute(answer.status) { answer = await fetch(store, threadId, "child-approvals") }
        return answer.list?.filter { ChildQuestion.of($0.item) != nil || $0.item.kind.type == "approval_request" }
    }

    nonisolated static func asksOlderRoute(_ status: Int?) -> Bool { status == 404 || status == 405 }

    private static func fetch(_ store: FondationStoreViewModel, _ threadId: String, _ path: String) async -> (status: Int?, list: [ChildRequestEntry]?) {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/\(path)")
        guard let (data, resp) = try? await DaemonClient.shared.data(from: url) else { return (nil, nil) }
        let status = (resp as? HTTPURLResponse)?.statusCode
        return (status, status == 200 ? try? JSONDecoder().decode([ChildRequestEntry].self, from: data) : nil)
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
    /// The sub-agents that waited when the card of a chat last read their requests. No entry: no card reads them.
    private var read: [String: Set<String>] = [:]
    func set(_ parent: String, _ children: Set<String>) {
        if shown[parent] != children { shown[parent] = children }
    }
    /// `seen`: the requests whose card is on screen now. A sub-agent counts as shown when none of its
    /// requests is out of sight, so the pill still tells of a card that is folded.
    func set(_ parent: String, _ requests: [(id: String, child: String)], seen: Set<String>) {
        let hidden = Set(requests.filter { !seen.contains($0.id) }.map(\.child))
        set(parent, Set(requests.map(\.child)).subtracting(hidden))
    }
    /// The card of a request is above the composer of `parent`.
    public func hasCard(in parent: String) -> Bool { shown[parent]?.isEmpty == false }
    func setRead(_ parent: String, _ children: Set<String>?) {
        if read[parent] != children { read[parent] = children }
    }
    /// `child` has a request answered inline in `parent`, or one the card is about to read: a pill that comes
    /// for the time of that reading only blinks.
    public func isShown(_ child: String, in parent: String) -> Bool {
        shown[parent]?.contains(child) == true || read[parent].map { !$0.contains(child) } ?? false
    }
}

/// The surface of the card: the opaque one of the approval card. It floats over the chat on the iPhone
/// and iPad, and what scrolls stays inside its corners.
struct ChildRequestsSurface: ViewModifier {
    #if os(iOS)
    var floats = true
    #else
    var floats = false // the Mac's composer is under the chat, not over it
    #endif

    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: ApprovalMetrics.radius, style: .continuous))
            .modifier(ApprovalCardSurface(padding: 0))
            .background { if floats { RequestGround() } }
    }
}

/// From the first line of the card to the bottom of the screen, no row of the chat shows: not between the
/// card and the composer, nor around the composer. What stands under the card in the same stack is drawn over it.
private struct RequestGround: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        FStyle.canvas(scheme)
            .padding(.top, 22) // the corners of the card stay over the chat
            .padding(.horizontal, -16) // the margins of the chat: a mark of a row stands in them
            .padding(.bottom, -1200) // past the bottom of any screen, a composer of many lines included
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The request that waits, above the composer: one card, and the next one after its answer. Past
/// `tallest` the card scrolls.
struct ChildRequestsCard: View {
    let store: FondationStoreViewModel
    let threadId: String
    let tallest: CGFloat
    @State private var queue = ChildRequestQueue()
    @State private var contentHeight: CGFloat = 1
    @State private var ready: String?
    @State private var panel = RequestCardPanel()
    @Environment(\.dynamicTypeSize) private var typeSize

    /// A question answered by a tap on an option has no answers to keep in view: it scrolls whole.
    static func scrollsWhole(_ item: TurnItem) -> Bool {
        if case .row? = ChildQuestion.of(item) { true } else { false }
    }

    var body: some View {
        // VStack, not Group: an empty Group has no view, so its .task would never start polling.
        VStack(spacing: 0) {
            if let entry = queue.current {
                Group {
                    if Self.scrollsWhole(entry.item) {
                        // A ScrollView has no ideal height: measure the card and cap it at its maximum.
                        ScrollView {
                            card(entry)
                                .padding(.vertical, 6)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: max(1, min(contentHeight, tallest)))
                    } else {
                        card(entry)
                            .padding(.vertical, 6)
                            .environment(\.requestCardPlace, RequestCardPlace(panel: panel, id: entry.id))
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [id = entry.id] in panel.setWhole($0, id) }
                    }
                }
                .id(entry.id)
                // A card that comes under the finger does not take the tap meant for the last one.
                .allowsHitTesting(ready == entry.id)
                .modifier(ChildRequestsSurface())
                #if os(iOS)
                .measuresRequestRoom(panel)
                .padding(.bottom, 8)
                #endif
                // The largest text needs all the room there is.
                .onChange(of: typeSize.isAccessibilitySize ? .infinity : tallest, initial: true) { _, most in panel.tallest = most }
                .task(id: entry.id) {
                    try? await Task.sleep(for: .milliseconds(400))
                    if !Task.isCancelled { ready = entry.id }
                }
            }
        }
        // At once when a sub-agent starts or stops waiting, and every 3 s.
        .task(id: waitingChildren) {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onDisappear {
            ChildRequestsInline.shared.set(threadId, [])
            ChildRequestsInline.shared.setRead(threadId, nil)
        }
    }

    private var waitingChildren: Set<String> {
        Set(WaitingChats.below(threadId, in: store.shell?.activeThreads ?? []).map(\.id))
    }

    @ViewBuilder private func card(_ entry: ChildRequestEntry) -> some View {
        if entry.item.kind.type == "user_input_request" {
            ChildQuestionView(store: store, entry: entry, place: queue.place,
                              text: $queue[text: entry.id], drafts: $queue[form: entry.id]) { await end(entry, sent: $0) }
        } else {
            ChildApprovalRow(store: store, entry: entry, place: queue.place) { await end(entry, sent: $0) }
        }
    }

    private func end(_ entry: ChildRequestEntry, sent: Bool) async {
        if sent { queue.end(entry.id) }
        await refresh(answered: sent ? entry.threadId : nil)
    }

    /// `answered`: the sub-agent that just got its answer. The list of chats may still say that it waits.
    private func refresh(answered: String? = nil) async {
        let children = waitingChildren.subtracting([answered].compactMap { $0 })
        let list = await ChildRequestsAPI.inline(store, threadId: threadId)
        guard !Task.isCancelled else { return }
        if let list {
            var next = queue
            next.take(list)
            if next != queue { queue = next }
            ChildRequestsInline.shared.set(threadId, Set(next.waiting.map(\.threadId)))
        }
        // Also when nothing could be read: the pill then tells what the card cannot.
        ChildRequestsInline.shared.setRead(threadId, children)
    }
}

private struct ChildApprovalRow: View {
    let store: FondationStoreViewModel
    let entry: ChildRequestEntry
    let place: String?
    /// Whether the daemon has the answer.
    let onEnd: (Bool) async -> Void
    @State private var responding = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ChildRequestHeader(title: "Approval from \(AgentRunText.cleanTitle(entry.title, role: nil))", place: place)
            // [CORE-1] The shared card; this endpoint takes no note.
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
                    if let error { AccessibilityNotification.Announcement(error).post() }
                    await onEnd(error == nil)
                    responding = false
                }
            }
            if let error {
                Text(error).textFont(13).foregroundStyle(FStyle.stop).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .e2eMarker("fd.child.approval", value: entry.item.kind.requestId ?? "")
    }
}

#if os(macOS)
/// The card of the Mac, above the composer: at most 320 pt.
public struct MacChildRequestsInline: View {
    let store: FondationStoreViewModel
    let threadId: String

    public init(store: FondationStoreViewModel, threadId: String) {
        self.store = store
        self.threadId = threadId
    }

    public var body: some View {
        // The main chat (#28) answers for every chat, read again on events.
        if threadId == MainChat.threadId, MainChatCenter.shared.isOn { MainChatComposerStack(store: store) } else {
            ChildRequestsCard(store: store, threadId: threadId, tallest: 320).id(threadId)
        }
    }
}
#endif
