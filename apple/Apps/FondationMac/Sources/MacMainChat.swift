import FondationKit
import SwiftUI

// The main chat (#28) in the Mac sidebar and in Settings. The state, the live view and the entries of
// the conversation are in FondationKit (MainChatCenter, MainChatLiveView, MainChatUpdatesRow).

@MainActor
enum MacMainChat {
    static let symbol = "bubble.left.and.text.bubble.right"

    static func start(_ store: FondationStoreViewModel) {
        // The Mac does not come to the front by itself: the chat is there when the person looks.
        MainChatCenter.shared.openChat = { [weak store] id in store?.selectedThreadId = id }
        MainChatCenter.shared.start(store)
    }

    /// The first click creates the chat; a refusal is the daemon's own sentence.
    static func open() {
        Task {
            await MainChatCenter.shared.open()
            showFailure()
        }
    }

    static func showFailure() {
        guard let said = MainChatCenter.shared.failure else { return }
        MainChatCenter.shared.failure = nil
        _ = ToastCenter.shared.show(.error, said, duration: 10)
    }
}

/// The first row of the sidebar. It is not in Pinned, and no hover action takes it away.
struct MacMainChatRow: View {
    let store: FondationStoreViewModel
    let selected: Bool
    let onOpen: (ThreadSummary) -> Void
    let menu: (ThreadSummary) -> [SMItem]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        switch MainChatCenter.shared.entry(store.shell?.activeThreads ?? []) {
        case .none:
            EmptyView()
        case .offer(let name):
            row(name, said: nil, waiting: false) { MacMainChat.open() }
                .disabled(MainChatCenter.shared.isOpening)
                .accessibilityHint("Opens one chat that follows all the others")
        case .chat(let name, let thread):
            let counts = MainChatCenter.shared.overview?.counts ?? [:]
            row(name, said: MainChatWords.headline(counts), waiting: (counts["waiting"] ?? 0) > 0) {
                if let thread { onOpen(thread) } else { MacMainChat.open() }
            }
            .onHover { inside in
                ShellRightClick.shared.provider = inside ? thread.map { t in { menu(t) } } : nil
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private func row(_ name: String, said: String?, waiting: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: MacMainChat.symbol).glyphFont(13)
                    .foregroundStyle(selected ? FStyle.fg(scheme) : FStyle.textMuted(scheme))
                    .frame(width: 18)
                Text(name)
                    .textFont(ReadingMetrics.macListTitle, weight: selected ? .semibold : .medium)
                    .foregroundStyle(selected ? FStyle.textStrong(scheme) : FStyle.text(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let said {
                    Text(said).textFont(12).lineLimit(1)
                        .foregroundStyle(waiting ? FStatus.needsYouColor : FStyle.textMuted(scheme))
                }
            }
            .padding(.leading, 8).padding(.trailing, 10)
            .frame(minHeight: 34)
            .background(selected ? FStyle.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.07) : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(FRowButtonStyle())
        .padding(.horizontal, 8)
        // The label alone: a replaced accessibility element loses the press of the button.
        .accessibilityLabel([name, said].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("fd.mainChat.row")
    }
}

/// Settings > Agents: the main chat, on or off. Nothing for a daemon that has none.
struct MacMainChatSetting: View {
    private var center: MainChatCenter { .shared }

    var body: some View {
        if let status = center.status {
            SSection("Chats") {
                SRow(status.name, info: "One chat follows all the others and tells you when one is done, stuck or needs you.") {
                    SSwitch(isOn: Binding(get: { center.isOn }, set: { on in
                        Task {
                            await center.turn(on: on)
                            MacMainChat.showFailure()
                        }
                    }), label: status.name)
                    .disabled(center.isOpening)
                    .accessibilityIdentifier("fd.settings.mainChat")
                }
            }
        }
    }
}
