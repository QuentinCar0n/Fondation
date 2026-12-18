// [ios-threads A] T3 apps/mobile ChildThreadApprovals.tsx : au-dessus du composer du parent, chaque
// approbation en attente d'un fil enfant (sous-agent, fil lié) avec « Approval from <titre> » et la
// carte PendingApprovalCard ; un échec affiche le message du démon ou « Failed to submit approval
// decision. » (accessibilityRole alert). Hauteur max min(320, moitié de l'écran), défilement.
#if os(iOS)
import SwiftUI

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
                // A ScrollView has no ideal height: measure the rows and cap the list at T3's maximum.
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(approvals) { entry in
                            MobileThreadAChildApprovalRow(store: store, entry: entry) { await refresh() }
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
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/child-approvals")
        guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode([MobileThreadAChildApproval].self, from: data) else { return }
        if list != approvals { approvals = list }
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
                .foregroundStyle(MT3.fg(scheme))
            VStack(alignment: .leading, spacing: 10) {
                Text("Approval needed")
                    .font(.system(size: 11, weight: .bold)).textCase(.uppercase).tracking(1.1)
                    .foregroundStyle(MT3.secondaryFg(scheme))
                Text(entry.item.kind.title ?? "Approval")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(MT3.fg(scheme))
                if let detail = entry.item.kind.command, !detail.isEmpty {
                    Text(detail).font(.system(size: 14)).foregroundStyle(MT3.secondaryFg(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let rid = entry.item.kind.requestId {
                    VStack(spacing: 8) {
                        MT3Button(label: "Allow once", tone: .primary, disabled: responding) { respond(rid, "accept") }
                        MT3Button(label: "Allow session", tone: .secondary, disabled: responding) { respond(rid, "acceptForSession") }
                        MT3Button(label: "Decline", tone: .danger, disabled: responding) { respond(rid, "decline") }
                    }
                }
            }
            .mt3Card()
            if let error {
                Text(error)
                    .font(.system(size: 14))
                    .foregroundStyle(MT3.dangerFg(scheme))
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
