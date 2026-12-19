import SwiftUI

// [bots] Settings rows with an icon in its category colour, as in the Health app's settings
// (Wave 2 of docs/design/2026-12-19-bots-review.md). The hues follow the data visual language:
// one hue per kind of thing, the same on Mac and iOS.

public extension BotSettingsItem {
    var symbol: String {
        switch self {
        case .autonomy: "shield.lefthalf.filled"
        case .canUse: "square.grid.2x2.fill"
        case .limits: "timer"
        case .checksIn: "sparkles"
        case .schedules: "calendar"
        case .engine: "cpu.fill"
        case .persona: "person.text.rectangle.fill"
        case .memory: "brain.head.profile"
        case .channels: "bubble.left.and.bubble.right.fill"
        case .team: "person.2.fill"
        case .workspace: "desktopcomputer"
        }
    }

    var hue: DataHue {
        switch self {
        case .autonomy: .mint
        case .canUse: .blue
        case .limits: .red
        case .checksIn: .accent
        case .schedules: .purple
        case .engine: .orange
        case .persona: .indigo
        case .memory: .purple
        case .channels: .teal
        case .team: .green
        case .workspace: .graphite
        }
    }
}

/// A white symbol on a rounded square of the hue: the icon at the start of a settings row.
public struct BotSettingsGlyph: View {
    let symbol: String
    let hue: DataHue
    @Environment(\.colorScheme) private var scheme
    #if os(macOS)
    private let side: CGFloat = 22
    private let radius: CGFloat = 6
    #else
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 29
    private let radius: CGFloat = 7
    #endif

    public init(_ symbol: String, hue: DataHue) {
        self.symbol = symbol
        self.hue = hue
    }

    public init(_ item: BotSettingsItem) {
        self.init(item.symbol, hue: item.hue)
    }

    public var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(hue.mark(scheme)))
            .accessibilityHidden(true)
    }
}
