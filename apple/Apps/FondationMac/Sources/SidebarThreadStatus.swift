import FondationKit
import SwiftUI

/// Status of a thread row (design review NAV-1, CORE-2 words): "Needs you" in amber with a dot,
/// "Working" with the spinner, "Failed" in red, "Done" in discreet green for a chat that just finished
/// and that the person has not opened since, else the age. A finished chat they have read says nothing,
/// as on the iPhone. "Expired": the turn ended before an answer to its request, until the chat is opened.
/// So "Needs you" and "Failed" stand out. A chat whose sub-agent or side chat waits needs you too (#12).
/// Words, symbols and tones come from the shared `FStatus` (FondationKit); "Working" keeps the Mac spinner.
enum SidebarThreadStatus: Equatable {
    case needsYou, working, failed, expired, done, age

    init(_ thread: ThreadSummary, childWaits: Bool = false, seen: Bool = false, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        if thread.waitsOnAnswer || childWaits {
            self = .needsYou
        } else if thread.runState.isWorking {
            self = .working
        } else if thread.runState.kind == "failed" {
            self = .failed
        } else if !seen && thread.requestExpired == true {
            self = .expired
        } else if !seen && thread.runState.kind == "completed" && nowMs - thread.updatedAtMs < 120_000 {
            self = .done
        } else {
            self = .age
        }
    }

    var word: String? {
        switch self {
        case .needsYou: FStatus.needsYou.label
        case .working: FStatus.working.label
        case .failed: FStatus.failed.label
        case .expired: ApprovalWords.expired
        case .done: FStatus.done.label
        case .age: nil
        }
    }
}

/// When the person last had each chat open, for this session.
@MainActor @Observable
final class SeenChats {
    static let shared = SeenChats()
    private var open: String?
    private var leftAtMs: [String: Int64] = [:]

    func moved(from old: String?, to new: String?) {
        if let old { leftAtMs[old] = Int64(Date().timeIntervalSince1970 * 1000) }
        open = new
    }

    /// Open now, or opened after its last update.
    func seen(_ thread: ThreadSummary) -> Bool {
        open == thread.id || (leftAtMs[thread.id] ?? 0) >= thread.updatedAtMs
    }
}

/// Status at the end of a thread row (sidebar card, grouped rows, lists).
struct ThreadStatusLabel: View {
    @Environment(\.colorScheme) private var scheme
    let thread: ThreadSummary
    /// A chat under it waits for an answer (`WaitingChats`).
    var childWaits = false

    var body: some View {
        let status = SidebarThreadStatus(thread, childWaits: childWaits, seen: SeenChats.shared.seen(thread))
        Group {
            switch status {
            case .needsYou:
                HStack(spacing: 5) {
                    Circle().fill(FStatus.needsYouColor).frame(width: 6, height: 6)
                    Text(FStatus.needsYou.label).fontWeight(.semibold)
                }
                .foregroundStyle(FStatus.needsYouColor)
            case .working:
                HStack(spacing: 4) {
                    SpinningDots(color: FStyle.working)
                    Text(FStatus.working.label)
                }
                .foregroundStyle(FStyle.working)
            case .failed:
                HStack(spacing: 4) {
                    Image(systemName: FStatus.failed.symbol).glyphFont(10)
                    Text(FStatus.failed.label).fontWeight(.medium)
                }
                .foregroundStyle(FStatus.failed.fTone.color)
            case .expired:
                HStack(spacing: 4) {
                    Image(systemName: "clock").font(.callout)
                    Text(ApprovalWords.expired)
                }
                .foregroundStyle(FStyle.textMuted(scheme))
            case .done:
                HStack(spacing: 4) {
                    Image(systemName: FStatus.done.symbol).glyphFont(11)
                    Text(FStatus.done.label)
                }
                .foregroundStyle(FStatus.done.fTone.color.opacity(0.85))
            case .age:
                Text(FStyle.relative(thread.updatedAtMs))
                    .foregroundStyle(FStyle.textMuted(scheme))
            }
        }
        .textFont(12)
        .lineLimit(1)
        .fixedSize()
        .help(status.word.map { "\($0) · \(FStyle.relative(thread.updatedAtMs))" } ?? "")
    }
}
