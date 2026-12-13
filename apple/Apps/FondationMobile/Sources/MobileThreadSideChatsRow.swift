import SwiftUI
import FondationKit

/// T3 ThreadSideChatsRow.tsx: the thread's side chats above the composer. Each chip opens the side chat
/// as a normal thread ("Open side chat <title>", ", needs approval" / ", needs input" with a dot); a long
/// press (or the VoiceOver action) offers "Delete side chat", confirmed like a thread delete.
struct MobileThreadSideChatsRow: View {
    let store: FondationStoreViewModel
    let threadId: String
    @State private var confirmDelete: ThreadSummary?

    static func sideChats(_ threads: [ThreadSummary], parent: String) -> [ThreadSummary] {
        threads.filter { $0.parentThreadId == parent && $0.isSideChat == true }
    }

    enum Need { case approval, input }

    static func need(_ t: ThreadSummary) -> Need? {
        if t.pendingApprovals > 0 { return .approval }
        if t.runState.isAwaitingInput { return .input }
        return nil
    }

    static func label(_ t: ThreadSummary) -> String {
        switch need(t) {
        case .approval: return "Open side chat \(t.title), needs approval"
        case .input: return "Open side chat \(t.title), needs input"
        case nil: return "Open side chat \(t.title)"
        }
    }

    var body: some View {
        let chats = Self.sideChats(store.shell?.activeThreads ?? [], parent: threadId)
        if !chats.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 12)).foregroundStyle(.secondary)
                Text("Side chats").font(.caption).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(chats) { chat in chip(chat) }
                    }
                    .padding(.trailing, 16)
                }
            }
            .padding(.leading, 16).padding(.vertical, 8)
            .alert("Delete thread?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), presenting: confirmDelete) { t in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { Task { await store.deleteThread(t.id) } }
            } message: { t in Text(t.title) }
        }
    }

    private func chip(_ chat: ThreadSummary) -> some View {
        let need = Self.need(chat)
        return Button {
            NotificationCenter.default.post(name: .mobileOpenThreadFromIssue, object: chat.id)
        } label: {
            HStack(spacing: 6) {
                if let need {
                    Circle().fill(need == .approval ? FondationPalette.amber : Color.indigo).frame(width: 6, height: 6)
                }
                Text(chat.title).font(.caption).lineLimit(1)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .frame(maxWidth: 192)
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) { confirmDelete = chat } label: { Label("Delete side chat", systemImage: "trash") }
        }
        .accessibilityLabel(Self.label(chat))
        .accessibilityAction(named: "Delete side chat") { confirmDelete = chat }
    }
}
