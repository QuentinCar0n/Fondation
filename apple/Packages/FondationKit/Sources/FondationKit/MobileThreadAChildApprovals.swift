// [ios-threads A] Apps/mobile ChildThreadApprovals.tsx : au-dessus du composer du parent, chaque
// approbation en attente d'un fil enfant (sous-agent, fil lié) avec « Approval from <titre> » et la
// carte PendingApprovalCard ; un échec affiche le message du démon ou « Failed to submit approval
// decision. » (accessibilityRole alert). Hauteur max min(320, moitié de l'écran), défilement.
#if os(iOS)
import SwiftUI
import FondationWidgetCore

typealias MobileThreadAChildApproval = ChildRequestEntry

public struct MobileThreadAChildApprovals: View {
    let store: FondationStoreViewModel
    let threadId: String
    @State private var approvals: [MobileThreadAChildApproval] = []
    @State private var contentHeight: CGFloat = 1
    /// The cards on screen now: the list scrolls past its maximum height.
    @State private var seen: Set<String> = []

    public init(store: FondationStoreViewModel, threadId: String) {
        self.store = store
        self.threadId = threadId
    }

    public var body: some View {
        // The main chat (#28) answers for every chat, read again on events.
        if threadId == MainChat.threadId, MainChatCenter.shared.isOn { MainChatComposerStack(store: store) } else { list }
    }

    private var list: some View {
        // VStack, not Group: an empty Group has no view, so its .task would never start polling.
        VStack(spacing: 0) {
            if !approvals.isEmpty {
                // A ScrollView has no ideal height: measure the rows and cap the list at its maximum.
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(approvals) { entry in
                            // #12: a sub-agent's question is answered here too (CoordinatorChildQuestions.swift).
                            Group {
                                if entry.item.kind.type == "user_input_request" {
                                    ChildQuestionView(store: store, entry: entry) { await refresh() }
                                } else {
                                    MobileThreadAChildApprovalRow(store: store, entry: entry) { await refresh() }
                                }
                            }
                            .onGeometryChange(for: Bool.self) { card in
                                let own = CGRect(origin: .zero, size: card.size)
                                let part = card.bounds(of: .scrollView)?.intersection(own).height ?? 0
                                return ChildRequestsInline.isSeen(height: own.height, visible: part)
                            } action: { on in
                                if on { seen.insert(entry.id) } else { seen.remove(entry.id) }
                            }
                            .onDisappear { seen.remove(entry.id) }
                        }
                    }
                    .padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: max(1, min(contentHeight, 320, UIScreen.main.bounds.height / 2)))
                .modifier(ChildRequestsSurface())
                .padding(.bottom, 8)
            }
        }
        .task(id: threadId) {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        // The pill "Subagent has a question" says nothing the card on screen already says.
        .onChange(of: seen) { _, _ in tellPill() }
        .onChange(of: approvals) { _, _ in tellPill() }
        .onChange(of: threadId) { old, _ in ChildRequestsInline.shared.set(old, []) }
        .onDisappear { ChildRequestsInline.shared.set(threadId, []) }
    }

    private func tellPill() {
        ChildRequestsInline.shared.set(threadId, approvals.map { ($0.id, $0.threadId) }, seen: seen)
    }

    private func refresh() async {
        // #12: approvals and questions of the sub-agents (CoordinatorChildRequests.swift).
        guard let shown = await ChildRequestsAPI.inline(store, threadId: threadId) else { return }
        if shown != approvals { approvals = shown }
    }
}

private struct MobileThreadAChildApprovalRow: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let entry: MobileThreadAChildApproval
    let onDone: () async -> Void
    @State private var responding = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Approval from \(AgentRunText.cleanTitle(entry.title, role: nil))")
                .textFont(14, weight: .bold)
                .foregroundStyle(MThread.fg(scheme))
            // [CORE-1] The shared card; this endpoint takes no note.
            ApprovalCard(
                subject: .command,
                requestId: entry.item.kind.requestId,
                message: entry.item.kind.title ?? "Approval",
                command: entry.item.kind.command,
                disabled: responding || entry.item.kind.requestId == nil,
                allowsNote: false
            ) { answer in
                if let rid = entry.item.kind.requestId { respond(rid, answer.scope.childDecision) }
            }
            if let error {
                Text(error)
                    .textFont(14)
                    .foregroundStyle(MThread.dangerFg(scheme))
                    .accessibilityAddTraits(.updatesFrequently)
                    .onAppear { UIAccessibility.post(notification: .announcement, argument: error) }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func respond(_ rid: String, _ decision: String) {
        guard !responding else { return }
        responding = true
        error = nil
        Task {
            error = await ChildRequestsAPI.approve(store, entry: entry, requestId: rid, decision: decision)
            if error == nil { await onDone() }
            responding = false
        }
    }
}
#endif
