import FondationKit
import SwiftUI

// Choix du thème de l'app avec aperçu vivant de chaque palette.
// Le choix est gardé sur l'appareil et copié dans le KV du démon (settings.appTheme) pour le Mac.

struct MobileThemePicker: View {
    var store: FondationStoreViewModel?
    @State private var themes = FondationThemeStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MSHeader("Theme")
            TextStack(spacing: 10) {
                ForEach(FondationThemeID.allCases) { t in
                    Button { select(t) } label: { MobileThemePreview(theme: t, selected: themes.theme == t) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(t.title) theme")
                        .accessibilityHint(t.subtitle)
                        .accessibilityAddTraits(themes.theme == t ? [.isButton, .isSelected] : .isButton)
                }
            }
            if themes.theme == .claude {
                MSSection {
                    MSSwitch(icon: "textformat", label: "Serif headings", hint: "Titles use a serif face, like Claude.",
                             isOn: Binding(get: { themes.claudeSerif }, set: { themes.claudeSerif = $0; push() }))
                }
            } else if themes.theme == .codex {
                MSSection {
                    MSSwitch(icon: "circle.lefthalf.filled", label: "Green accent", hint: "A subtle green instead of monochrome white.",
                             isOn: Binding(get: { themes.codexGreen }, set: { themes.codexGreen = $0; push() }))
                }
            }
        }
        .pageInfoSection(PageInfoText.localized("Theme"), PageInfoText.localized("Synced with your Mac."))
        .task { await store?.pullTheme() }
    }

    private func select(_ t: FondationThemeID) {
        withAnimation(MobileMotion.snappy) { themes.theme = t }
        push()
    }

    private func push() {
        guard let store else { return }
        Task { await store.pushTheme() }
    }
}

/// Mini écran de chat peint avec la palette sombre du thème.
struct MobileThemePreview: View {
    let theme: FondationThemeID
    let selected: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private var p: ThemePalette {
        ThemePalette.preview(theme, dark: true, mobile: true, codexGreen: FondationThemeStore.shared.codexGreen)
    }

    var body: some View {
        let p = p
        let large = typeSize.isAccessibilitySize
        let layout = large ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 8))
        layout {
            VStack(alignment: .leading, spacing: 5) {
                Text(theme == .claude ? "Aa" : theme == .codex ? "~/" : "Aa")
                    .glyphFont(13, weight: .semibold, design: theme == .claude ? .serif : theme == .codex ? .monospaced : .default)
                    .foregroundStyle(FStyle.hex(p.fg))
                Capsule().fill(FStyle.hex(p.fgMuted, 0.5)).frame(width: 46, height: 4)
                Capsule().fill(FStyle.hex(p.fgMuted, 0.35)).frame(width: 34, height: 4)
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(FStyle.hex(p.bubble))
                    .frame(width: 38, height: 12).frame(maxWidth: .infinity, alignment: .trailing)
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    Capsule().fill(FStyle.hex(p.fgMuted, 0.3)).frame(height: 4)
                    Circle().fill(FStyle.hex(theme == .codex && !FondationThemeStore.shared.codexGreen ? p.fg : p.accent))
                        .frame(width: 12, height: 12)
                        .overlay(Image(systemName: "arrow.up").glyphFont(6, weight: .bold)
                            .foregroundStyle(FStyle.hex(theme == .codex && !FondationThemeStore.shared.codexGreen ? p.canvas : p.onAccent)))
                }
                .padding(.horizontal, 6).frame(height: 18)
                .background(FStyle.hex(p.composerBg), in: Capsule())
                .overlay(Capsule().stroke(FStyle.hex(p.composerBorder), lineWidth: 0.5))
            }
            .padding(9)
            .frame(maxWidth: large ? 104 : .infinity)
            .frame(height: 112)
            .background(FStyle.hex(p.canvas), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(selected ? MStyle.primary : MStyle.fg.opacity(0.08), lineWidth: selected ? 2 : 1))
            Text(theme.title).textFont(14, weight: selected ? .semibold : .regular)
                .foregroundStyle(selected ? MStyle.fg : MStyle.muted)
                .minimumScaleFactor(0.7).textLines(1, large: 1)
        }
        .frame(maxWidth: .infinity, alignment: large ? .leading : .center)
        .contentShape(Rectangle())
    }
}
