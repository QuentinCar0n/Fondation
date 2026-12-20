import FondationKit
import SwiftUI

/// Carte d'une palette d'accent (Réglages > Appearance) : miniature nette de l'app en clair et en
/// sombre côte à côte, nom, pastilles des deux accents, état choisi (anneau d'accent et coche),
/// survol (bord plus net, légère élévation). Un clic choisit la palette pour les deux apparences ;
/// le menu garde les choix clair seul, sombre seul, dupliquer, exporter, supprimer.
struct AccentPaletteCard<MenuContent: View>: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    let light: UInt32
    let dark: UInt32
    /// Palette utilisée en clair, en sombre, ou les deux.
    let usedLight: Bool
    let usedDark: Bool
    let select: () -> Void
    @ViewBuilder let menu: () -> MenuContent
    @State private var hover = false

    private var selected: Bool { usedLight || usedDark }
    /// Accent de l'apparence courante, pour l'anneau de sélection.
    private var ring: Color { FStyle.hex(scheme == .dark ? dark : light) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: select) {
                AccentPalettePreview(light: light, dark: dark)
                    .frame(height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(selected ? "Use \(name) theme, currently active" : "Use \(name) theme")

            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    swatch(light)
                    swatch(dark)
                }
                Text(name)
                    .font(SFont.ui(13, .medium))
                    .foregroundStyle(SettingsColors.strong(scheme))
                    .lineLimit(1)
                if selected && usedLight != usedDark {
                    Text(usedLight ? "Light" : "Dark")
                        .font(SFont.ui(11, .medium))
                        .foregroundStyle(SettingsColors.muted(scheme))
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(FStyle.hex(AccentMath.bestOn(scheme == .dark ? dark : light)), ring)
                        .accessibilityHidden(true)
                }
                Menu { menu() } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SettingsColors.muted(scheme))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .opacity(hover || selected ? 1 : 0.55)
                .accessibilityLabel("\(name) theme options")
            }
            .frame(height: 20)
            .padding(.top, 8)
            .padding(.horizontal, 4)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SettingsColors.themeCard(scheme))
                .shadow(color: .black.opacity(hover ? (scheme == .dark ? 0.35 : 0.08) : 0), radius: 8, y: 3)
        )
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(ring, lineWidth: 2)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(hover ? SettingsColors.strong(scheme).opacity(0.22) : SettingsColors.themeCardBorder(scheme), lineWidth: 1)
            }
        }
        .offset(y: hover && !selected ? -1 : 0)
        .animation(.easeOut(duration: 0.14), value: hover)
        .onHover { hover = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func swatch(_ c: UInt32) -> some View {
        Circle().fill(FStyle.hex(c)).frame(width: 10, height: 10)
            .overlay(Circle().strokeBorder(scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.1), lineWidth: 0.5))
    }
}
