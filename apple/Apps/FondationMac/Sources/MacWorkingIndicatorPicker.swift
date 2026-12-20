import FondationKit
import SwiftUI

// Appearance : style de la ligne vivante de fin de fil (Auto, Claude, Codex, Conductor, Minimal).
// Cartes avec aperçu animé, choix synchronisé avec l'iPhone par le même KV que le thème (settings.appTheme).

struct MacWorkingIndicatorPicker: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var themes = FondationThemeStore.shared

    private let columns = [GridItem(.adaptive(minimum: 196, maximum: 400), spacing: 11.5)]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SText(text: "Working indicator", size: 15, weight: .semibold, lineHeight: 24)
                .foregroundStyle(SettingsColors.strong(scheme))
                .padding(.horizontal, 16)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 11.5) {
                ForEach(WorkingIndicatorStyle.allCases) { s in card(s) }
            }
            .padding(.horizontal, 16)
        }
        .padding(.bottom, 28)
        .accessibilityIdentifier("working-indicator-picker")
    }

    private var palette: AgentThinkingIndicator.Palette {
        .init(fg: FStyle.fg(scheme), muted: FStyle.fgMuted(scheme), tertiary: FStyle.textDim(scheme))
    }

    /// Auto avec le thème courant (fil sans fournisseur connu : Minimal pour).
    private var autoResolved: WorkingIndicatorStyle { WorkingIndicatorStyle.auto.resolved(theme: themes.theme, providerInstanceId: "") }

    private func card(_ s: WorkingIndicatorStyle) -> some View {
        let sel = themes.workingIndicator == s
        let shown = s == .auto ? autoResolved : s
        return Button {
            withAnimation(.easeOut(duration: 0.18)) { themes.workingIndicator = s }
            Task { await store.pushTheme() }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                SVisibleWorkingPreview(style: shown, palette: palette)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .background(FStyle.canvas(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(SettingsColors.themeCardBorder(scheme), lineWidth: 0.5))
                    .clipped()
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(s.title).font(SFont.ui(13, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                        if s == .auto {
                            Text(autoResolved.title).font(SFont.ui(10.5, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(SettingsColors.themeCardBorder(scheme), in: Capsule())
                        }
                        Spacer(minLength: 0)
                        if sel {
                            Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(FStyle.accent(scheme))
                        }
                    }
                    Text(s.subtitle).font(SFont.ui(11.5)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1)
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
        .accessibilityLabel(sel ? "\(s.title) working indicator, selected" : "\(s.title) working indicator")
        .accessibilityHint(s.subtitle)
        .accessibilityAddTraits(sel ? [.isSelected] : [])
    }
}

/// Live preview only while on screen: five previews ticking 30 times a second laid the whole
/// Settings page out again on every tick, even scrolled far away (scroll profile). Off screen it
/// shows the same row at rest, with the same size.
struct SVisibleWorkingPreview: View {
    let style: WorkingIndicatorStyle
    let palette: AgentThinkingIndicator.Palette
    @State private var onScreen = false
    var body: some View {
        Group {
            if onScreen {
                WorkingIndicatorPreview(style: style, palette: palette)
            } else {
                AgentWorkingRow(style: style, t: 0, elapsed: 12, tokens: style == .claude ? 380 + 12 * 41 : nil, seed: 3,
                                palette: palette, fontSize: 12.5, animated: false)
                    .accessibilityHidden(true)
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { onScreen = $0 }
    }
}
