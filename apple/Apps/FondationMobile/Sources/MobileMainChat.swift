import FondationKit
import SwiftUI

// The main chat (#28) in the lists and Settings of the iPhone and iPad. The state, the live view and
// the entries of the conversation are in FondationKit (MainChatCenter, MainChatLiveView,
// MainChatUpdatesRow).

enum MobileMainChat {
    static let symbol = "bubble.left.and.text.bubble.right"

    @MainActor static func start(_ store: FondationStoreViewModel) {
        MainChatCenter.shared.openChat = { NotificationCenter.default.post(name: .mobileB2PushThread, object: $0) }
        MainChatCenter.shared.start(store)
    }

    /// The first tap creates the chat; a refusal is the daemon's own sentence.
    @MainActor static func open() {
        Task {
            await MainChatCenter.shared.open()
            showFailure()
        }
    }

    @MainActor static func showFailure() {
        guard let said = MainChatCenter.shared.failure else { return }
        MainChatCenter.shared.failure = nil
        MobileToastCenter.shared.failure(said)
    }
}

/// The first row of the chats list, on iPhone and in the iPad sidebar. While a search runs it stays
/// only when it matches.
struct MobileMainChatRow: View {
    let store: FondationStoreViewModel
    var query = ""
    var messageHits: Set<String> = []
    var selectedThreadId: String?
    let onOpen: (String) -> Void

    var body: some View {
        switch MainChatCenter.shared.entry(store.shell?.activeThreads ?? []) {
        case .none:
            EmptyView()
        case .offer(let name):
            if matches(name) {
                MobileChatsDestinationRow(icon: MobileMainChat.symbol, title: name, identifier: "fd.mainChat.row") { MobileMainChat.open() }
                    .accessibilityHint("Opens one chat that follows all the others")
                    .disabled(MainChatCenter.shared.isOpening)
            }
        case .chat(let name, _):
            if matches(name) {
                let counts = MainChatCenter.shared.overview?.counts ?? [:]
                let said = MainChatWords.headline(counts)
                MobileChatsDestinationRow(icon: MobileMainChat.symbol, title: name, value: said,
                                          status: (counts["waiting"] ?? 0) > 0 ? (FStatus.needsYouColor, FStatus.needsYou.label) : nil,
                                          identifier: "fd.mainChat.row") { onOpen(MainChat.threadId) }
                    .mobileSelectedRowBackground(selectedThreadId == MainChat.threadId)
                    .accessibilityLabel([name, said].compactMap { $0 }.joined(separator: ", "))
                    .accessibilityHint("Opens the chat")
            }
        }
    }

    private func matches(_ name: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || name.localizedCaseInsensitiveContains(q) || messageHits.contains(MainChat.threadId)
    }
}

/// Settings > Chat defaults: the main chat, on or off. Nothing on a Mac whose daemon has none.
struct MobileMainChatSection: View {
    private var center: MainChatCenter { .shared }

    var body: some View {
        if let status = center.status {
            MSSection {
                MSSwitch(icon: MobileMainChat.symbol, label: status.name,
                         hint: "One chat follows all the others and tells you when one is done, stuck or needs you.",
                         isOn: Binding(get: { center.isOn }, set: { on in
                             Task {
                                 await center.turn(on: on)
                                 MobileMainChat.showFailure()
                             }
                         }), disabled: center.isOpening)
                    .accessibilityIdentifier("fd.settings.mainChat")
            }
        }
    }
}
