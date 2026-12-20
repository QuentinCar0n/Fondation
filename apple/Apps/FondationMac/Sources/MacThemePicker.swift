import FondationKit
import SwiftUI

// Thème de l'app : trois cartes avec aperçu vivant (variante claire et sombre),
// options propres au thème, synchronisation avec l'iPhone par le KV du démon (settings.appTheme).

struct MacThemePicker: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var themes = FondationThemeStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SText(text: "Theme", size: 15, weight: .semibold, lineHeight: 24)
                .foregroundStyle(SettingsColors.strong(scheme))
                .padding(.horizontal, 16)
            HStack(spacing: 11.5) {
                ForEach(FondationThemeID.allCases) { t in card(t) }
            }
            .padding(.horizontal, 16)
            if themes.theme == .claude {
                SSection("Claude") {
                    SRow("Serif headings", "Titles use a serif face.") {
                        SSwitch(isOn: Binding(get: { themes.claudeSerif }, set: { themes.claudeSerif = $0; push() }), label: "Serif headings")
                    }
                }
            } else if themes.theme == .codex {
                SSection("Codex") {
                    SRow("Green accent", "A subtle green instead of the monochrome accent.") {
                        SSwitch(isOn: Binding(get: { themes.codexGreen }, set: { themes.codexGreen = $0; push() }), label: "Green accent")
                    }
                }
            }
        }
        .padding(.bottom, 28)
        .task { await store.pullTheme() }
    }

    private func card(_ t: FondationThemeID) -> some View {
        let sel = themes.theme == t
        return Button {
            withAnimation(.easeOut(duration: 0.18)) { themes.theme = t }
            push()
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    MacThemeMiniWindow(palette: .preview(t, dark: false, codexGreen: themes.codexGreen), theme: t)
                    MacThemeMiniWindow(palette: .preview(t, dark: true, codexGreen: themes.codexGreen), theme: t)
                }
                .frame(height: 110)
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.title).font(SFont.ui(13, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                    Text(t.subtitle).font(SFont.ui(11.5)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsColors.themeCard(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                if sel {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(FStyle.accent(scheme), lineWidth: 2).padding(1)
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(SettingsColors.themeCardBorder(scheme), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sel ? "Use \(t.title) theme, currently active" : "Use \(t.title) theme")
    }

    private func push() { Task { await store.pushTheme() } }
}

/// Fenêtre miniature : barre latérale, messages, composer et bouton d'envoi aux couleurs du thème.
struct MacThemeMiniWindow: View {
    let palette: ThemePalette
    let theme: FondationThemeID
    var body: some View {
        let p = palette
        // Et Codex monochrome : bouton d'envoi clair (fg), comme dans l'app.
        let monoSend = theme == .fondation || p.accent == p.fg
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(0..<4) { i in
                    Capsule().fill(FStyle.hex(p.fgMuted, i == 0 ? 0.6 : 0.3)).frame(width: i == 0 ? 22 : 18, height: 3)
                }
                Spacer()
            }
            .padding(6)
            .frame(width: 34)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(FStyle.hex(p.sidebar))
            VStack(alignment: .leading, spacing: 5) {
                Text("Aa").font(.system(size: 10, weight: .semibold, design: theme == .claude ? .serif : theme == .codex ? .monospaced : .default))
                    .foregroundStyle(FStyle.hex(p.fg))
                Capsule().fill(FStyle.hex(p.fgMuted, 0.45)).frame(width: 40, height: 3)
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(FStyle.hex(p.bubble))
                    .frame(width: 30, height: 9).frame(maxWidth: .infinity, alignment: .trailing)
                Spacer(minLength: 0)
                HStack(spacing: 3) {
                    Capsule().fill(FStyle.hex(p.fgMuted, 0.3)).frame(height: 3)
                    Circle().fill(FStyle.hex(monoSend ? p.fg : p.accent)).frame(width: 10, height: 10)
                }
                .padding(.horizontal, 5).frame(height: 15)
                .background(FStyle.hex(p.composerBg), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(FStyle.hex(p.composerBorder), lineWidth: 0.5))
            }
            .padding(6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(FStyle.hex(p.canvas))
        }
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(FStyle.hex(p.border), lineWidth: 0.5))
    }
}
