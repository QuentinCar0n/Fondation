import FondationKit
import SwiftUI

// Scroll-to-end control of a thread (design review, "Revenir dans l'app"): the round chevron while
// nothing new arrived, a glass capsule "3 new messages" once messages land below the reader, or only
// the count while a sub-agent's request has its card there (NewMessagesWords.swift). The
// count starts when the control appears (the reader left the end), by message ordinal, so earlier
// pages loaded above never count.

struct MobileScrollToEndControl: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    let action: () -> Void
    /// Last message ordinal when the reader left the end; nil until the page is there.
    @State private var baseline: UInt64?

    var body: some View {
        let count = newCount
        Group {
            if count > 0 {
                Button(action: action) {
                    Label(NewMessagesWords.label(count, beside: ChildRequestsInline.shared.hasCard(in: threadId)), systemImage: "arrow.down")
                        .textFont(13, weight: .semibold)
                        .foregroundStyle(MStyle.fg)
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(count)))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 28)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().stroke(MStyle.border.opacity(0.6), lineWidth: 0.5))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(MobileOpacityPress())
                .accessibilityLabel("\(NewMessagesWords.spoken(count)). Scroll to end")
                .accessibilityIdentifier("fd.thread.newMessages")
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9)))
            } else {
                MobileScrollToEndButton(action: action)
            }
        }
        .animation(reduceMotion ? MobileMotion.fade : MobileMotion.spring, value: count > 0)
        .onAppear { if baseline == nil { baseline = lastOrdinal } }
        .onChange(of: store.currentPage?.thread.id) { _, _ in baseline = lastOrdinal }
    }

    private var messages: [TurnItem] {
        guard let page = store.currentPage, page.thread.id == threadId else { return [] }
        return page.items.filter { ["assistant_message", "user_message", "media"].contains($0.kind.type) }
    }

    private var lastOrdinal: UInt64? {
        guard store.currentPage?.thread.id == threadId else { return nil }
        return messages.map(\.ordinal).max() ?? 0
    }

    private var newCount: Int {
        guard let baseline else { return 0 }
        return messages.filter { $0.ordinal > baseline }.count
    }
}
