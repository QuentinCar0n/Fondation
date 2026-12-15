import FondationKit
import SwiftUI

// Choix du thème de l'app (T3, Claude, Codex) avec aperçu vivant de chaque palette.
// Le choix est gardé sur l'appareil et copié dans le KV du démon (settings.appTheme) pour le Mac.

struct MobileThemePicker: View {
    var store: FondationStoreViewModel?
    @State private var themes = FondationThemeStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MSHeader("Theme")
            HStack(spacing: 10) {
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
            MSNote("Synced with your Mac.")
        }
        .task { await store?.pullTheme() }
    }

    private func select(_ t: FondationThemeID) {
        withAnimation(.easeOut(duration: 0.2)) { themes.theme = t }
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

    private var p: ThemePalette {
        ThemePalette.preview(theme, dark: true, mobile: true, codexGreen: FondationThemeStore.shared.codexGreen)
    }

    var body: some View {
        let p = p
        VStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Text(theme == .claude ? "Aa" : theme == .codex ? "~/" : "Aa")
                    .font(.system(size: 13, weight: .semibold, design: theme == .claude ? .serif : theme == .codex ? .monospaced : .default))
                    .foregroundStyle(T3.hex(p.fg))
                Capsule().fill(T3.hex(p.fgMuted, 0.5)).frame(width: 46, height: 4)
                Capsule().fill(T3.hex(p.fgMuted, 0.35)).frame(width: 34, height: 4)
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(T3.hex(p.bubble))
                    .frame(width: 38, height: 12).frame(maxWidth: .infinity, alignment: .trailing)
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    Capsule().fill(T3.hex(p.fgMuted, 0.3)).frame(height: 4)
                    Circle().fill(T3.hex(theme == .codex && !FondationThemeStore.shared.codexGreen ? p.fg : p.accent))
                        .frame(width: 12, height: 12)
                        .overlay(Image(systemName: "arrow.up").font(.system(size: 6, weight: .bold))
                            .foregroundStyle(T3.hex(theme == .codex && !FondationThemeStore.shared.codexGreen ? p.canvas : p.onAccent)))
                }
                .padding(.horizontal, 6).frame(height: 18)
                .background(T3.hex(p.composerBg), in: Capsule())
                .overlay(Capsule().stroke(T3.hex(p.composerBorder), lineWidth: 0.5))
            }
            .padding(9)
            .frame(maxWidth: .infinity)
            .frame(height: 112)
            .background(T3.hex(p.canvas), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(selected ? T3M.primary : T3M.fg.opacity(0.08), lineWidth: selected ? 2 : 1))
            Text(theme.title).font(.system(size: 14, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? T3M.fg : T3M.muted)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}
