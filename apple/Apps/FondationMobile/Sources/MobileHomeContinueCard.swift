import FondationKit
import SwiftUI

/// Home screen, cold open (design review): when a thread waits for the user or a turn is running,
/// a glass card above the composer says so and opens it. A thread that needs the user wins over
/// one that works; the most recent of each kind.
struct MobileHomeContinueCard: View {
    let store: FondationStoreViewModel

    struct Pick: Equatable {
        let thread: ThreadSummary
        let needsYou: Bool
    }

    static func pick(_ threads: [ThreadSummary]) -> Pick? {
        let open = threads.filter { $0.isSideChat != true && $0.archivedAtMs == nil }
        let needs = open.filter { $0.pendingApprovals > 0 || $0.runState.isAwaitingInput }
            .max { $0.updatedAtMs < $1.updatedAtMs }
        if let needs { return Pick(thread: needs, needsYou: true) }
        let working = open.filter { $0.runState.isWorking }.max { $0.updatedAtMs < $1.updatedAtMs }
        return working.map { Pick(thread: $0, needsYou: false) }
    }

    var body: some View {
        if let p = Self.pick(store.shell?.activeThreads ?? []) {
            Button {
                Haptics.tap()
                NotificationCenter.default.post(name: .mobileB2PushThread, object: p.thread.id)
            } label: {
                HStack(spacing: 12) {
                    icon(p)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.thread.title.isEmpty ? "Untitled chat" : p.thread.title)
                            .font(.subheadline.weight(.semibold)).foregroundStyle(T3M.fg).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true) // whole lines, never cut (G3 audit)
                        status(p)
                    }
                    Spacer(minLength: 4)
                    Text("Continue").font(.footnote.weight(.semibold)).foregroundStyle(T3M.fg.opacity(0.8))
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(T3M.muted)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 56)
                .fondationGlass(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Continue \(p.thread.title)")
            .accessibilityValue(p.needsYou ? "Needs you" : "Working")
            .accessibilityIdentifier("fd.home.continue")
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private func icon(_ p: Pick) -> some View {
        let tint = p.needsYou ? T3M.warning : T3M.muted
        return Image(systemName: p.needsYou ? "hand.raised.fill" : "bubble.left.and.text.bubble.right")
            .font(.system(size: 14, weight: .semibold)).foregroundStyle(tint)
            .frame(width: 32, height: 32)
            .background(tint.opacity(0.14), in: Circle())
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func status(_ p: Pick) -> some View {
        if p.needsYou {
            Text("Needs you").font(.caption.weight(.medium)).foregroundStyle(T3M.warning)
        } else if let start = p.thread.runState.startedAtMs {
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                let mins = max(0, Int(ctx.date.timeIntervalSince1970 - Double(start) / 1000) / 60)
                Text(mins < 1 ? "Working" : "Working · \(mins)m").font(.caption).foregroundStyle(T3M.muted)
            }
        } else {
            Text("Working").font(.caption).foregroundStyle(T3M.muted)
        }
    }
}
