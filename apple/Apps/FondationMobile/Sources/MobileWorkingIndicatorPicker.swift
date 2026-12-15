import FondationKit
import SwiftUI

// Appearance : style de la ligne vivante de fin de fil (Auto, Claude, Codex, Conductor, Minimal).
// Une carte par style avec aperçu animé ; choix synchronisé avec le Mac (KV du démon, settings.appTheme).

struct MobileWorkingIndicatorPicker: View {
    var store: FondationStoreViewModel?
    @State private var themes = FondationThemeStore.shared

    private var autoResolved: WorkingIndicatorStyle { WorkingIndicatorStyle.auto.resolved(theme: themes.theme, providerInstanceId: "") }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MSHeader("Working indicator")
            VStack(spacing: 8) {
                ForEach(WorkingIndicatorStyle.allCases) { s in option(s) }
            }
            MSNote("Shown at the end of a thread while the agent works. Synced with your Mac.")
        }
        .accessibilityIdentifier("working-indicator-picker")
    }

    private func option(_ s: WorkingIndicatorStyle) -> some View {
        let sel = themes.workingIndicator == s
        return Button { select(s) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(s.title).font(.system(size: 15, weight: sel ? .semibold : .regular)).foregroundStyle(T3M.fg)
                    if s == .auto {
                        Text(autoResolved.title).font(.system(size: 11, weight: .medium)).foregroundStyle(T3M.muted)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(T3M.fg.opacity(0.08), in: Capsule())
                    }
                    Spacer(minLength: 0)
                    Image(systemName: sel ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18))
                        .foregroundStyle(sel ? T3M.primary : T3M.chevron)
                }
                WorkingIndicatorPreview(style: s == .auto ? autoResolved : s,
                                        palette: .init(fg: T3M.fg, muted: T3M.muted, tertiary: T3M.tertiary),
                                        fontSize: 13)
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                    .clipped()
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(sel ? T3M.primary : T3M.fg.opacity(0.08), lineWidth: sel ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(s.title) working indicator")
        .accessibilityHint(s.subtitle)
        .accessibilityAddTraits(sel ? [.isButton, .isSelected] : .isButton)
    }

    private func select(_ s: WorkingIndicatorStyle) {
        withAnimation(.easeOut(duration: 0.2)) { themes.workingIndicator = s }
        guard let store else { return }
        Task { await store.pushTheme() }
    }
}
