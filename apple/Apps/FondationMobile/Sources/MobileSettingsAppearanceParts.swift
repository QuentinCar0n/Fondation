import SwiftUI
import FondationKit

// Parts of Settings > Appearance (MobileSettingsAppearance.swift).

/// Color scheme tile: a stylised phone on a card, an accent ring when chosen, the label under it
/// (same structure and sizes as the theme cards, MobileThemePreview).
struct MSSchemeTile: View {
    let mode: String
    let label: String
    let selected: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            let large = typeSize.isAccessibilitySize
            let layout = large ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 8))
            layout {
                phone
                    .frame(maxWidth: large ? 104 : .infinity)
                    .frame(height: 112)
                    .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(selected ? MStyle.primary : MStyle.fg.opacity(0.08), lineWidth: selected ? 2 : 1))
                Text(LocalizedStringKey(label)).textFont(14, weight: selected ? .semibold : .regular)
                    .foregroundStyle(selected ? MStyle.fg : MStyle.muted)
                    .minimumScaleFactor(0.7).textLines(1, large: 1)
            }
            .frame(maxWidth: .infinity, alignment: large ? .leading : .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(label)))
        .accessibilityHint(Text("Color scheme"))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var phone: some View {
        ZStack {
            screen(light: mode != "dark")
            // System: the same screen, its right half dark.
            if mode == "system" {
                screen(light: false).mask { HStack(spacing: 0) { Color.clear; Color.black } }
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
        VStack(alignment: .leading, spacing: 10) {
            MSHeader("Color scheme")
            TextStack(spacing: 10) {
                ForEach(Self.modes, id: \.id) { mode in
                    MSSchemeTile(mode: mode.id, label: mode.label, selected: scheme == mode.id) { scheme = mode.id }
                }
            }
        }
    }
}
