import FondationKit
import SwiftUI

/// Home screen, cold open (design review): when a thread waits for the user or a turn is running,
/// one quiet line above the composer says so and opens it. A thread that needs the user wins over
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
        // A working thread only counts while the Mac answers: offline, nothing proves it still runs.
        let threads = store.shell?.activeThreads ?? []
        if let p = Self.pick(threads), p.needsYou || store.isConnected {
            Button {
                Haptics.tap()
                NotificationCenter.default.post(name: .mobileB2PushThread, object: p.thread.id)
            } label: {
                // One quiet line (minimal home, 2026-12-19): status mark, title, state, chevron.
                HStack(spacing: 8) {
                    mark(p)
                    // Its ideal width when it fits, so a short title is never measured a hair short
                    // (the audit read "Question" as clipped, E2E G3); two whole lines otherwise.
                    ViewThatFits(in: .horizontal) {
                        title(p).fixedSize()
                        title(p).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)
                    status(p)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(T3M.tertiary)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // One element: its label says the title and its value the state, so the line's texts are
            // not separate elements (the audit read the short title as clipped, E2E G3).
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Continue \(p.thread.title)")
            .accessibilityValue(p.needsYou ? "Needs you" : "Working")
            .accessibilityIdentifier("fd.home.continue")
            .transition(.opacity)
        }
    }

    private func title(_ p: Pick) -> some View {
        Text(p.thread.title.isEmpty ? "Untitled chat" : p.thread.title)
            .font(.subheadline.weight(.medium)).foregroundStyle(T3M.fg)
    }

    private func mark(_ p: Pick) -> some View {
        Group {
            if p.needsYou {
                Circle().fill(T3M.warning).frame(width: 7, height: 7)
            } else {
                ProgressView().controlSize(.mini).tint(T3M.muted)
            }
        }
        .frame(width: 16)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func status(_ p: Pick) -> some View {
        if p.needsYou {
            Text("Needs you").font(.footnote).foregroundStyle(T3M.warning).fixedSize()
        } else if let start = p.thread.runState.startedAtMs {
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                Text(ElapsedFormat.short(fromMs: start, to: ctx.date))
                    .font(.footnote).monospacedDigit().foregroundStyle(T3M.muted).fixedSize()
            }
        }
    }
}
