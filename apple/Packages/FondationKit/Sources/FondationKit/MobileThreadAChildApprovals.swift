// [ios-threads A] Apps/mobile ChildThreadApprovals.tsx : au-dessus du composer du parent, chaque
// approbation en attente d'un fil enfant (sous-agent, fil lié) avec « Approval from <titre> » et la
// carte PendingApprovalCard ; un échec affiche le message du démon ou « Failed to submit approval
// decision. » (accessibilityRole alert). Hauteur max min(320, moitié de l'écran), défilement.
#if os(iOS)
import SwiftUI
import FondationWidgetCore

struct MobileThreadAChildApproval: Decodable, Identifiable, Equatable {
    let threadId: String
    let title: String
    let item: TurnItem
    var id: String { "\(threadId)|\(item.kind.requestId ?? item.id)" }
    enum CodingKeys: String, CodingKey { case threadId = "thread_id", title, item }
}

public struct MobileThreadAChildApprovals: View {
    let store: FondationStoreViewModel
    let threadId: String
    @State private var approvals: [MobileThreadAChildApproval] = []
    @State private var contentHeight: CGFloat = 1

    public init(store: FondationStoreViewModel, threadId: String) {
        self.store = store
        self.threadId = threadId
    }

    public var body: some View {
        // VStack, not Group: an empty Group has no view, so its .task would never start polling.
        VStack(spacing: 0) {
            if !approvals.isEmpty {
                // A ScrollView has no ideal height: measure the rows and cap the list at its maximum.
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(approvals) { entry in
                            // #12: a sub-agent's question is answered here too (CoordinatorChildQuestions.swift).
                            if entry.item.kind.type == "user_input_request" {
                                ChildQuestionRow(store: store, threadId: entry.threadId, title: entry.title,
                                                 item: entry.item) { await refresh() }
                            } else {
                                MobileThreadAChildApprovalRow(store: store, entry: entry) { await refresh() }
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: max(1, min(contentHeight, 320, UIScreen.main.bounds.height / 2)))
            }
        }
        .task(id: threadId) {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func refresh() async {
        // #12: approvals and simple questions of the sub-agents; an older daemon has approvals only.
        var list = await fetch("child-requests")
        if list == nil { list = await fetch("child-approvals") }
        guard let list else { return }
        let shown = list.filter { ChildQuestionRow.answersInline($0.item) || $0.item.kind.type == "approval_request" }
        if shown != approvals { approvals = shown }
    }

    private func fetch(_ path: String) async -> [MobileThreadAChildApproval]? {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/\(path)")
        guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode([MobileThreadAChildApproval].self, from: data)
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
            Text("Approval from \(entry.title)")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(MThread.fg(scheme))
            // [CORE-1] The shared card; this endpoint takes no note.
            ApprovalCard(
                subject: .command,
                message: entry.item.kind.title ?? "Approval",
                command: entry.item.kind.command,
                disabled: responding || entry.item.kind.requestId == nil,
                allowsNote: false
            ) { answer in
                if let rid = entry.item.kind.requestId { respond(rid, answer.scope.childDecision) }
            }
            if let error {
                Text(error)
                    .font(.system(size: 14))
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
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(entry.threadId)/child-approvals/\(rid)"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["decision": decision])
            let result = try? await DaemonClient.shared.data(for: req)
            let code = (result?.1 as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code) {
                await onDone()
            } else {
                let text = result.flatMap { String(data: $0.0, encoding: .utf8) }?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                error = text.isEmpty ? "Failed to submit approval decision." : text
            }
            responding = false
        }
    }
}
#endif
