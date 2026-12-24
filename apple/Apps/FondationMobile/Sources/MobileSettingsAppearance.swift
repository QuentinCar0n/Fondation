import SwiftUI
import FondationKit

// Settings > Appearance (moved out of MobileSettingsPages.swift). Every control here writes a key a
// screen reads (MobilePref); a control with nothing to apply it is hidden, its stored value kept.

// MARK: - Appearance (SettingsAppearanceRouteScreen.tsx + appearance/sections)

struct MobileAppearanceSettings: View {
    /// Démon où le thème est copié (settings.appTheme), pour le Mac.
    var store: FondationStoreViewModel? = nil
    @AppStorage("fondation.mobile.theme") private var theme = "fondation"
    @AppStorage("fondation.mobile.themeLight") private var themeLight = "fondation"
    @AppStorage("fondation.mobile.themeDark") private var themeDark = "fondation"
    /// Read by every screen (`mobileColorScheme()`, MobileColors.swift).
    @AppStorage(MobilePref.colorScheme.key) private var scheme = MobilePref.defaultColorScheme
    /// Read by the timeline (`timelineReplyScale`, set at the root).
    @AppStorage(MobilePref.baseFontSize.key) private var baseFontSize = MobilePref.defaultBaseFontSize
    /// Read by the terminal screen, which also changes it with a pinch.
    @AppStorage(MobilePref.terminalFontSize.key) private var terminalSize = MobileTerminalPrefs.defaultSize
    /// Read by the usage limit bars (MobileScreensUsageLimits).
    @AppStorage(MobilePref.usageShowUsed.key) private var showUsed = false
    /// Read by the diff panel (DiffInspectorView), shared with the Mac setting.
    @AppStorage(SharedPrefs.wordWrap) private var wordWrap = SharedPrefs.wordWrapDefault
    // Read at the root (MobileTextStyle.swift): the app's text, the replies and their code.
    @AppStorage(MobilePref.font.key) private var font = "system"
    @AppStorage(MobilePref.monoFont.key) private var monoFont = "system"
    @AppStorage(MobilePref.renderMath.key) private var renderMath = true
    @AppStorage(MobilePref.codeCustomSize.key) private var codeCustom = false
    @AppStorage(MobilePref.codeFontSize.key) private var codeSize = MobilePref.defaultCodeFontSize
    /// Read by the thread timeline (TimelineBlock.cached, MobileToolCalls).
    @AppStorage(MobilePref.toolCalls.key) private var toolCalls = MobileToolCalls.defaultValue
    @UIModeSetting private var uiMode

    /// Palettes d'accent : source unique `AccentPalette.all` (FondationKit), la même que sur le Mac.
    /// Les anciens identifiants (fondation, chat, grove, ocean, ember, iris) restent valides par alias.
    static let themes: [AccentPalette] = AccentPalette.all

    // Word break drives the diff panel's wrapping and the code blocks of replies (SharedPrefs.wordWrap).
    var body: some View {
        MSPage(spacing: 21) {
            MobileThemePicker(store: store)
            // Plan, 3.3 : Theme, Color scheme et Text size en mode simple, le reste en mode avancé.
            if uiMode == .advanced { MobileWorkingIndicatorPicker(store: store) }
            MSColorSchemePicker(scheme: $scheme)
            if uiMode == .advanced {
                VStack(alignment: .leading, spacing: 12) {
                    MSHeader("Accent palettes")
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                        ForEach(Self.themes) { t in
                            MSThemeCard(palette: t, selected: AccentPalette.canonicalID(theme) == t.id,
                                        lightSelected: AccentPalette.canonicalID(themeLight) == t.id,
                                        darkSelected: AccentPalette.canonicalID(themeDark) == t.id) {
                                theme = t.id; themeLight = t.id; themeDark = t.id
                            }
                            // One palette for light, another for dark (AccentStore).
                            .contextMenu {
                                Button("Use for light mode only", systemImage: "sun.max") { themeLight = t.id }
                                Button("Use for dark mode only", systemImage: "moon") { themeDark = t.id }
                            }
                        }
                    }
                }
            }
            MSSection("Text") {
                Text("The quick brown fox jumps over the lazy dog.")
                    .textFont(MobilePref.messagePoints(baseFontSize: baseFontSize))
                    .foregroundStyle(MStyle.fg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 14)
                    .accessibilityElement(children: .combine)
                MSSeparator()
                MSSliderRow(icon: "textformat.size", label: "Message text size", value: $baseFontSize, range: MobilePref.baseFontSizeRange,
                            step: 1, valueLabel: "\(Int(MobilePref.messagePoints(baseFontSize: baseFontSize).rounded())) pt")
                    .pageInfoNote(PageInfoText.localized("Message text size"), PageInfoText.localized("Size of the agent's replies in chats."))
                if uiMode == .advanced {
                    MSSeparator(icon: true)
                    MSMenuRow(icon: "textformat", label: "Font", options: MobilePref.fonts.map { ($0.id, $0.label, $0.detail) },
                              selection: $font)
                    MSSeparator(icon: true)
                    MSMenuRow(icon: "chevron.left.forwardslash.chevron.right", label: "Monospace font",
                              options: MobilePref.monoFonts.map { ($0.id, $0.label, $0.detail) }, selection: $monoFont)
                    MSSwitch(icon: "x.squareroot", label: "Render math",
                             hint: "Show TeX formulas in replies, such as $x^2$ or \\[x^2\\], as math symbols.",
                             isOn: $renderMath, separated: true)
                }
            }
            if uiMode == .advanced {
                MSSection("Terminal") {
                    MSCodePreview(lines: ["$ fondation --version", "fondation 1.0.0"], size: terminalSize)
                    MSSeparator()
                    MSSliderRow(icon: "textformat.size", label: "Font size", value: $terminalSize,
                                range: MobileTerminalPrefs.minSize...MobileTerminalPrefs.maxSize, step: MobileTerminalPrefs.step,
                                valueLabel: String(format: "%.1f pt", terminalSize))
                        .pageInfoNote(PageInfoText.localized("Font size"), PageInfoText.localized("Pinch the terminal to change it there too."))
                }
                MSSection("Code & Diffs") {
                    MSCodePreview(lines: ["function formatUser(user) {", "  return user.name.trim();", "}"],
                                  size: codeCustom ? codeSize : MobilePref.defaultCodeFontSize, numbered: true)
                    MSSeparator()
                    MSSwitch(icon: "chevron.left.forwardslash.chevron.right", label: "Custom font size",
                             hint: "Off, code follows Text size.", isOn: $codeCustom)
                    if codeCustom {
                        MSSeparator(icon: true)
                        MSSliderRow(icon: "textformat.size", label: "Font size", value: $codeSize,
                                    range: MobilePref.codeFontSizeRange, step: 1, valueLabel: "\(Int(codeSize)) pt")
                    }
                    MSSwitch(icon: "text.word.spacing", label: "Word break", hint: "Wrap long lines in diffs by default.",
                             isOn: $wordWrap, separated: true)
                }
                MSSection("Tool calls in chat",
                          info: "Hide the commands, edits, and searches agents run. Hide successful keeps failures. Zen shows only final answers. Approvals, questions, and errors always show.") {
                    MSChoiceGroup(options: MobileToolCalls.options.map { ($0.id, $0.label, nil) }, selection: toolCalls) { toolCalls = $0 }
                }
                MSSection {
                    MSSwitch(icon: "chart.bar", label: "Show usage consumed", hint: "Fill usage limit bars from 0% to 100% used instead of draining the remaining allowance.", isOn: $showUsed)
                    MSLinkRow(icon: "text.alignleft", label: "Chat rows", separated: true) { MobileThreadRowsSettings().navigationTitle("Chat rows").navigationBarTitleDisplayMode(.inline) }
                }
            }
        }
    }
}

/// Carte de palette : miniature nette de l'app en clair et en sombre côte à côte, nom et pastilles,
/// anneau d'accent et coche quand elle est choisie. Un toucher la choisit pour les deux apparences.
struct MSThemeCard: View {
    let palette: AccentPalette
    let selected: Bool
    var lightSelected = false
    var darkSelected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                AccentPalettePreview(light: palette.light, dark: palette.dark)
                    .frame(height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(MStyle.overlay.opacity(0.08), lineWidth: 1))
                HStack(spacing: 6) {
                    Circle().fill(FStyle.hex(palette.light)).frame(width: 10, height: 10)
                    Circle().fill(FStyle.hex(palette.dark)).frame(width: 10, height: 10)
                    Text(palette.name).textFont(15, weight: .medium).foregroundStyle(MStyle.fg).lineLimit(1)
                    if selected || lightSelected || darkSelected, lightSelected != darkSelected {
                        Text(lightSelected ? "Light" : "Dark").textFont(12).foregroundStyle(MStyle.muted)
                    }
                    Spacer(minLength: 0)
                    if selected || lightSelected || darkSelected {
                        Image(systemName: "checkmark.circle.fill").glyphFont(16, weight: .semibold)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(FStyle.hex(AccentMath.bestOn(palette.dark)), FStyle.hex(palette.dark))
                    }
                }
                .padding(.horizontal, 4)
            }
            .padding(8)
            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous)
                    .strokeBorder(selected ? FStyle.hex(palette.dark) : MStyle.border, lineWidth: selected ? 2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(palette.name) theme")
        .accessibilityHint("Sets both light and dark appearances")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// SliderRow : icône, libellé, valeur, puis curseur entre deux symboles de taille.
struct MSSliderRow: View {
    let icon: String
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let valueLabel: String
    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: MSMetrics.rowIconGap) {
                Image(systemName: icon).glyphFont(17).frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                Text(label).textFont(MSType.body)
                Spacer()
                Text(valueLabel).textFont(MSType.footnote).foregroundStyle(MStyle.muted).monospacedDigit()
            }
            HStack(spacing: 10) {
                Image(systemName: "textformat.size.smaller").glyphFont(13).foregroundStyle(MStyle.muted)
                Slider(value: $value, in: range, step: step).accessibilityLabel(label).accessibilityValue(valueLabel)
                Image(systemName: "textformat.size.larger").glyphFont(17).foregroundStyle(MStyle.muted)
            }
        }
        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, MSMetrics.hig.vPad)
    }
}

/// FontMenuRow : SettingsRow dont l'appui ouvre un menu natif avec coche.
struct MSMenuRow: View {
    let icon: String
    let label: String
    let options: [(String, String, String?)]
    @Binding var selection: String
    var body: some View {
        Menu {
            ForEach(options, id: \.0) { o in
                Button { selection = o.0 } label: {
                    if selection == o.0 { Label(o.1, systemImage: "checkmark") } else { Text(o.1) }
                    if let d = o.2 { Text(d) }
                }
            }
        } label: {
            MSRowLayout(icon: icon, label: label, detail: options.first { $0.0 == selection }?.1)
                .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityLabel("\(label), \(options.first { $0.0 == selection }?.1 ?? "")")
    }
}

/// Aperçu Terminal / Code (TerminalAppearancePreview, CodeAppearancePreview).
struct MSCodePreview: View {
    let lines: [String]
    let size: Double
    var numbered = false
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                HStack(spacing: 12) {
                    if numbered { Text("\(i + 1)").foregroundStyle(MStyle.tertiary).frame(width: 18, alignment: .trailing) }
                    Text(l).foregroundStyle(MStyle.fg).lineLimit(1)
                }
            }
        }
        .textFont(size, design: .monospaced)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }
}
