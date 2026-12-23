import SwiftUI
import FondationKit

// Parts of Settings > Appearance (MobileSettingsAppearance.swift).

/// Color scheme tile: a stylised phone, its label, an accent ring when chosen.
struct MSSchemeTile: View {
    let mode: String
    let label: String
    let selected: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            let large = typeSize.isAccessibilitySize
            let layout = large ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 7))
            layout {
                phone
                Text(LocalizedStringKey(label)).textFont(17, weight: selected ? .semibold : .regular)
                    .foregroundStyle(selected ? MStyle.fg : MStyle.muted)
            }
            .frame(maxWidth: .infinity, alignment: large ? .leading : .center)
            .padding(.vertical, 10).padding(.horizontal, large ? 14 : 0)
            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous)
                .stroke(selected ? MStyle.primary : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(label)))
        .accessibilityHint(Text("Color scheme"))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var phone: some View {
        HStack(spacing: 0) {
            if mode == "system" {
                screen(light: true).frame(maxWidth: .infinity).clipped()
                screen(light: false).frame(maxWidth: .infinity).clipped()
            } else {
                screen(light: mode == "light")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(3)
        .frame(width: 48, height: 84)
        .background(MStyle.adaptive(light: 0xE4E4E6, dark: 0x0E0E0E), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(MStyle.chipStrong, lineWidth: 1.5))
    }

    /// The thumbnail screen: accent dot, message bars, bottom bar.
    private func screen(light: Bool) -> some View {
        let bg = light ? Color.white : FStyle.hex(0x161717)
        let ink = light ? FStyle.hex(0xD9D9D9) : FStyle.hex(0x3A3A3A)
        let strong = FStyle.hex(0x8A8A8A)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                Circle().fill(MStyle.primary).frame(width: 5, height: 5)
                Capsule().fill(strong).frame(width: 16, height: 3)
            }
            Spacer().frame(height: 4)
            Capsule().fill(ink).frame(width: 22, height: 5)
            Capsule().fill(ink).frame(width: 14, height: 5)
            RoundedRectangle(cornerRadius: 3).fill(ink).frame(width: 20, height: 8).frame(maxWidth: .infinity, alignment: .trailing)
            Spacer(minLength: 0)
            Capsule().fill(strong).frame(width: 14, height: 3).frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 5).padding(.top, 8).padding(.bottom, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(bg)
    }
}

/// Settings > Appearance > Color scheme: System, Light, Dark.
struct MSColorSchemePicker: View {
    @Binding var scheme: String

    static let modes: [(id: String, label: String)] = [("system", "System"), ("light", "Light"), ("dark", "Dark")]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MSHeader("Color scheme")
            TextStack(spacing: 8) {
                ForEach(Self.modes, id: \.id) { mode in
                    MSSchemeTile(mode: mode.id, label: mode.label, selected: scheme == mode.id) { scheme = mode.id }
                }
            }
        }
    }
}
