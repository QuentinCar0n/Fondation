@_exported import FondationWidgetCore
import SwiftUI

// FStatus (defined in FondationWidgetCore/FStatus.swift so widgets share it) seen from the apps:
// its FondationUI tone and one label view. Read by the Mac sidebar, the iOS chat list, bot pages,
// the menu bar, Live Activities, widgets and notifications.

public extension FStatus {
    /// Matching FondationUI tone, for pills (`FPill(status.label, systemImage: status.symbol, tone: status.fTone)`).
    var fTone: FTone {
        switch tone {
        case .needsYou: .needsYou
        case .primary, .secondary: .neutral
        case .danger: .danger
        case .success: .success
        }
    }

    /// Status of a bot from what the apps know of it. A bot that waits on the user, or cannot go on
    /// without them (blocked), needs you; paused or stopped by the global stop, paused.
    init(bot status: BotStatus, waiting: Bool, allStopped: Bool) {
        switch status {
        case .waitingApproval, .blocked: self = .needsYou; return
        default: break
        }
        if waiting { self = .needsYou; return }
        if allStopped { self = .paused; return }
        switch status {
        case .paused, .stopped: self = .paused
        case .working: self = .working
        default: self = .idle
        }
    }
}

/// A status word with its mark: "Needs you" is amber and semibold, the rest regular in its tone.
public struct FStatusLabel: View {
    public enum Mark: Sendable {
        case none
        /// A 6 pt dot, for "Needs you" only (other statuses show no mark).
        case dot
        /// The status symbol.
        case symbol
    }

    let status: FStatus
    let size: CGFloat
    let mark: Mark
    let text: String?

    /// `text` replaces the word (a bot's current action) while keeping the status color.
    public init(_ status: FStatus, size: CGFloat = 12, mark: Mark = .symbol, text: String? = nil) {
        self.status = status
        self.size = size
        self.mark = mark
        self.text = text
    }

    public var body: some View {
        HStack(spacing: 4) {
            switch mark {
            case .none:
                EmptyView()
            case .dot:
                if status.isNeedsYou { Circle().fill(status.color).frame(width: 6, height: 6) }
            case .symbol:
                Image(systemName: status.symbol).font(.system(size: size - 1, weight: .semibold))
            }
            Text(text ?? status.label).lineLimit(1)
        }
        .font(.system(size: size, weight: status.isNeedsYou ? .semibold : .regular))
        .foregroundStyle(status.color)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text.map { "\(status.label), \($0)" } ?? status.label)
    }
}
