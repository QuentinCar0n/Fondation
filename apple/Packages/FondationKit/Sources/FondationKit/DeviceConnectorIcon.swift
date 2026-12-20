import SwiftUI

/// Icône façon app d'un connecteur (Mail bleu, Calendrier blanc et rouge, Santé cœur rose…),
/// commune au Mac et à l'iPhone.
public struct DeviceConnectorIcon: View {
    let kind: DeviceConnectorKind
    var size: CGFloat

    public init(kind: DeviceConnectorKind, size: CGFloat = 30) {
        self.kind = kind
        self.size = size
    }

    private var style: (bg: [Color], fg: Color) {
        switch kind {
        case .email: ([FStyle.hex(0x5AC8FA), FStyle.hex(0x1A73E8)], .white)
        case .calendar: ([.white, FStyle.hex(0xF2F2F7)], FStyle.hex(0xFF3B30))
        case .contacts: ([FStyle.hex(0xC7C7CC), FStyle.hex(0x8E8E93)], .white)
        case .reminders: ([.white, FStyle.hex(0xF2F2F7)], FStyle.hex(0xFF9500))
        case .passwords: ([FStyle.hex(0x7D7AFF), FStyle.hex(0x3634A3)], .white)
        case .health: ([.white, FStyle.hex(0xF2F2F7)], FStyle.hex(0xFF2D55))
        case .finances: ([FStyle.hex(0x4CD964), FStyle.hex(0x1E8E3E)], .white)
        case .location: ([FStyle.hex(0x64B5FF), FStyle.hex(0x0A60FF)], .white)
        }
    }

    public var body: some View {
        let s = style
        Image(systemName: kind.symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(s.fg)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: s.bg, startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
            )
            .accessibilityHidden(true)
    }
}
