import SwiftUI
import AVFoundation
import FondationKit

// Pages de réglages iOS, sur le modèle de l'app iOS de T3 (apps/mobile/src/features/settings/*RouteScreen.tsx).
// Une page par ligne de la liste Settings, mêmes sections, libellés, contrôles et pieds que T3.
// Réglages de l'appareil : @AppStorage "fondation.mobile.*". Réglages de l'environnement : ServerSettings
// (routes settings de fondationd) ou KV "settings.*", lus à l'ouverture et écrits à chaque changement.

/// Aiguillage depuis MobileSettingsPage (MobileNativeTabs.swift) : titre de la ligne vers sa page.
struct MobileSettingsDetail: View {
    @Bindable var store: FondationStoreViewModel
    let title: String

    var body: some View {
        switch title {
        // Les 6 sections et les 4 sections avancées (MobileSettingsHome.swift, plan section 3).
        case "Account": MobileSettingsAccountSection(store: store)
        case "General": MobileGeneralSettings(store: store)
        case "Agents": MobileSettingsAgentsSection(store: store)
        case "Projects": MobileSettingsProjectsSection(store: store)
        case "Git & pull requests", "Browser & devices", "Automations & bots", "Data & storage":
            MobileSettingsAdvancedSection(store: store, title: title)
        // Pages existantes, joignables par leur titre (recherche, palette, liens profonds).
        case "Appearance": MobileAppearanceSettings(store: store)
        case "Thread rows": MobileThreadRowsSettings()
        case "Chat": MobileChatSettings()
        case "Navigation tabs": MobileNavigationTabsSettings()
        case "Keyboard": MobileKeyboardSettings()
        case "Voice": MobileSettingsVoice(store: store)
        case "Notifications": MobileSettingsNotifications(store: store)
        case "Providers": MobileSettingsProviders(store: store)
        case "Threads": MobileThreadsSettings(store: store).msPageChrome("Chat defaults", store: store)
        case "Scheduled tasks": MobileScheduledTasksSettings(store: store)
        case "Project settings": MobileProjectsSettings(store: store).msPageChrome("Project settings", store: store)
        case "Source control & issues": MobileSourceControlSettings(store: store).msPageChrome("Source control & issues", store: store)
        case "Worktrees": MobileWorktreesSettings(store: store).msPageChrome("Worktrees", store: store)
        case "Maintenance": MobileMaintenanceSettings(store: store).msPageChrome("Maintenance", store: store)
        case "Labs": MobileLabsSettings(store: store)
        case "About": MobileAboutSettings(store: store)
        case "Archive": MobileArchivedThreadsScreen(store: store).navigationTitle("Archived chats")
        case "Customize": MobileSettingsAgentsSection(store: store)
        case "Skills": MobileSkillsPage(store: store)
        case "MCP servers": MobileMcpServersPage(store: store)
        case "Connectors": MobileConnectorsScreen(store: store)
        case "Memory": MobileMemorySettings(store: store)
        case "Widgets": MobileMyWidgetsScreen(store: store)
        case "Client Storage": MobileClientStorage(store: store)
        case "Database Storage": MobileDatabaseStoragePage(store: store)
        case "Crash Reports": MobileSettingsDiagnostics(store: store)
        default:
            if let section = MSLegacyRoutes.section(for: title) {
                MobileSettingsPage(store: store, title: section)
            } else {
                MSPage { MSNote("Nothing to configure here yet.") }
            }
        }
    }
}

/// Nom de la machine du daemon, comme T3 affiche le libellé de l'environnement.
@MainActor
func msHostLabel(_ store: FondationStoreViewModel) -> String {
    store.shell?.environment.hostname ?? "This Mac"
}

// MARK: - General (SettingsProjectGroupingRouteScreen.tsx)

struct MobileGeneralSettings: View {
    var store: FondationStoreViewModel? = nil
    @AppStorage("fondation.mobile.language") private var language = "system"
    @AppStorage("fondation.mobile.projectGrouping") private var grouping = "repository"
    @AppStorage("fondation.mobile.workingSection") private var workingSection = true
    @AppStorage("fondation.mobile.useLastProject") private var useLastProject = true
    @AppStorage("fondation.mobile.enterSends") private var enterSends = false
    @UIModeSetting private var uiMode

    static let languages: [(String, String, String?)] = [
        ("system", "System default", nil), ("en", "English", nil), ("fr", "Français", nil),
        ("de", "Deutsch", nil), ("es", "Español", nil), ("ja", "日本語", nil), ("zh", "中文", nil),
    ]
    private let groupings: [(String, String, String?)] = [
        ("repository", "Group by repository", "Matching repositories appear as one project."),
        ("repository_path", "Group by repository path", "Keep monorepo paths separate."),
        ("separate", "Keep separate", "Show every workspace as its own project."),
    ]

    /// Section 2 General (plan, 3.1) : Language, Appearance, Voice, Send with. Le reste : avancé.
    var body: some View {
        MSPage {
            MSSection {
                MSLinkRow(icon: "globe", label: "Language", value: Self.languages.first { $0.0 == language }?.1 ?? "System default") {
                    MSChoicePage(title: "Language", options: Self.languages, selection: $language)
                }
                MSLinkRow(icon: "paintbrush", label: "Appearance", separated: true) {
                    MobileAppearanceSettings(store: store).msPageChrome("Appearance")
                }
                if let store {
                    MSLinkRow(icon: "mic", label: "Voice", separated: true) { MobileSettingsVoice(store: store) }
                }
            }
            // Plan, 3.3 : « Send with » (iOS Return key, Mac Send shortcut), même réglage que Keyboard.
            MSSection("Send with", footer: "With a hardware keyboard.") {
                MSChoiceGroup(options: [(true, "Return", "Return sends the message. Shift-Return inserts a new line."),
                                        (false, "Command-Return", "Return inserts a new line. Command-Return sends the message.")],
                              selection: enterSends) { enterSends = $0 }
            }
            if uiMode == .advanced {
                MSSection("Project grouping") {
                    MSChoiceGroup(options: groupings, selection: grouping) { grouping = $0 }
                }
                MSSection("Sidebar", footer: "Groups running threads at the top of the list.") {
                    MSSwitch(icon: "bolt.circle", label: "Working section", hint: "Fold working and monitoring threads into a Working section. They return to the top of the list when they need you. While this is on, active threads are ordered by time and cannot be moved.", isOn: $workingSection)
                }
                MSSection("New threads") {
                    MSSwitch(icon: "square.and.pencil", label: "Use last project", hint: "Start new threads in the last project you used on this device.", isOn: $useLastProject)
                }
                MobileOpenOnLaunchSection()
                MSSection {
                    MSLinkRow(icon: "bubble.left.and.bubble.right", label: "Chat") { MobileChatSettings().msPageChrome("Chat") }
                    MSLinkRow(icon: "text.alignleft", label: "Thread rows", separated: true) { MobileThreadRowsSettings().msPageChrome("Thread rows") }
                    MSLinkRow(icon: "line.3.horizontal", label: "Navigation tabs", separated: true) { MobileNavigationTabsSettings().msPageChrome("Navigation tabs") }
                }
            }
        }
        .msPageChrome("General")
    }
}

// MARK: - Appearance (SettingsAppearanceRouteScreen.tsx + appearance/sections)

struct MobileAppearanceSettings: View {
    /// Démon où le thème est copié (settings.appTheme), pour le Mac.
    var store: FondationStoreViewModel? = nil
    @AppStorage("fondation.mobile.colorScheme") private var scheme = "system"
    @AppStorage("fondation.mobile.theme") private var theme = "fondation"
    @AppStorage("fondation.mobile.themeLight") private var themeLight = "fondation"
    @AppStorage("fondation.mobile.themeDark") private var themeDark = "fondation"
    @AppStorage("fondation.mobile.baseFontSize") private var baseFontSize = 16.0
    @AppStorage("fondation.mobile.font") private var font = "system"
    @AppStorage("fondation.mobile.monoFont") private var monoFont = "system"
    @AppStorage("fondation.mobile.renderMath") private var renderMath = true
    @AppStorage("fondation.mobile.terminalCustomSize") private var terminalCustom = false
    @AppStorage("fondation.mobile.terminalFontSize") private var terminalSize = 11.5
    @AppStorage("fondation.mobile.codeCustomSize") private var codeCustom = false
    @AppStorage("fondation.mobile.codeFontSize") private var codeSize = 12.0
    @AppStorage("fondation.mobile.wordBreak") private var wordBreak = false
    @AppStorage("fondation.mobile.toolCalls") private var toolCalls = "show-all"
    @AppStorage("fondation.mobile.usageShowUsed") private var showUsed = false
    @UIModeSetting private var uiMode

    /// Palettes d'accent : source unique `AccentPalette.all` (FondationKit), la même que sur le Mac.
    /// Les anciens identifiants (fondation, chat, grove, ocean, ember, iris) restent valides par alias.
    static let themes: [AccentPalette] = AccentPalette.all

    var body: some View {
        MSPage(spacing: 21) {
            MobileThemePicker(store: store)
            // Plan, 3.3 : Color scheme, Theme et Text size en mode simple, le reste en mode avancé.
            if uiMode == .advanced { MobileWorkingIndicatorPicker(store: store) }
            VStack(alignment: .leading, spacing: 8) {
                MSHeader("Color scheme")
                HStack(spacing: 8) {
                    ForEach([("system", "System"), ("light", "Light"), ("dark", "Dark")], id: \.0) { mode in
                        MSSchemeTile(mode: mode.0, label: mode.1, selected: scheme == mode.0) { scheme = mode.0 }
                    }
                }
            }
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
                        // T3 themeHalves : une palette pour le clair, une autre pour le sombre.
                        .contextMenu {
                            Button("Use for light mode only", systemImage: "sun.max") { themeLight = t.id }
                            Button("Use for dark mode only", systemImage: "moon") { themeDark = t.id }
                        }
                    }
                }
            }
            }
            MSSection("Text") {
                Text("The quick brown fox jumps over the lazy dog.").font(.system(size: baseFontSize)).foregroundStyle(T3M.fg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 14)
                .accessibilityElement(children: .combine)
                MSSeparator()
                MSSliderRow(icon: "textformat.size", label: "Text size", value: $baseFontSize, range: 11...22, step: 1, valueLabel: "\(Int(baseFontSize)) pt")
                if uiMode == .advanced {
                MSSeparator(icon: true)
                MSMenuRow(icon: "textformat", label: "Font", options: [("system", "System", "SF Pro"), ("dm-sans", "DM Sans", nil)], selection: $font)
                MSSeparator(icon: true)
                MSMenuRow(icon: "chevron.left.forwardslash.chevron.right", label: "Monospace font",
                          options: [("system", "System", "SF Mono"), ("meslo", "MesloLGS NF", "Includes Nerd Font symbols")], selection: $monoFont)
                MSSwitch(icon: "plusminus", label: "Render math", isOn: $renderMath, separated: true)
                }
            }
            if uiMode == .advanced {
            MSSection("Terminal") {
                MSCodePreview(lines: ["$ fondation --version", "fondation 1.0.0"], size: terminalSize)
                MSSeparator()
                MSSwitch(icon: "terminal", label: "Custom font size", isOn: $terminalCustom)
                if terminalCustom {
                    MSSeparator(icon: true)
                    MSSliderRow(icon: "textformat.size", label: "Font size", value: $terminalSize, range: 8...20, step: 0.5, valueLabel: String(format: "%.1f pt", terminalSize))
                }
            }
            MSSection("Code & Diffs") {
                MSCodePreview(lines: ["function formatUser(user) {", "  return user.name.trim();", "}"], size: codeSize, numbered: true)
                MSSeparator()
                MSSwitch(icon: "chevron.left.forwardslash.chevron.right", label: "Custom font size", isOn: $codeCustom)
                if codeCustom {
                    MSSeparator(icon: true)
                    MSSliderRow(icon: "textformat.size", label: "Font size", value: $codeSize, range: 8...20, step: 1, valueLabel: "\(Int(codeSize)) pt")
                }
                MSSwitch(icon: "text.word.spacing", label: "Word break", isOn: $wordBreak, separated: true)
            }
            MSSection("Tool calls in chat", footer: "Approvals, questions and errors always show.",
                      info: "Hide the commands, edits, and searches agents run. Hide successful keeps failures. Zen shows only final answers. Approvals, questions, and errors always show.") {
                MSChoiceGroup(options: [("show-all", "Show all", nil), ("hide-successful", "Hide successful", nil),
                                        ("hide-all", "Hide all", nil), ("zen", "Zen", nil)], selection: toolCalls) { toolCalls = $0 }
            }
            MSSection {
                MSSwitch(icon: "chart.bar", label: "Show usage consumed", hint: "Fill usage limit bars from 0% to 100% used instead of draining the remaining allowance.", isOn: $showUsed)
                MSLinkRow(icon: "text.alignleft", label: "Thread rows", separated: true) { MobileThreadRowsSettings().navigationTitle("Thread rows").navigationBarTitleDisplayMode(.inline) }
            }
            }
        }
    }
}

/// Tuile Color scheme : téléphone stylisé, libellé, bordure bleue quand choisie.
struct MSSchemeTile: View {
    let mode: String
    let label: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                phone
                Text(label).font(.system(size: 17, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? T3M.fg : T3M.muted)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous).stroke(selected ? T3M.primary : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label) appearance")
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
        .background(T3.hex(0x0E0E0E), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(T3.hex(0x2A2A2A), lineWidth: 1.5))
    }

    /// Écran stylisé de la vignette T3 : point bleu, barres de messages, barre du bas.
    private func screen(light: Bool) -> some View {
        let bg = light ? Color.white : T3.hex(0x161717)
        let ink = light ? T3.hex(0xD9D9D9) : T3.hex(0x3A3A3A)
        let strong = light ? T3.hex(0x8A8A8A) : T3.hex(0x8A8A8A)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                Circle().fill(T3M.primary).frame(width: 5, height: 5)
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
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
                HStack(spacing: 6) {
                    Circle().fill(T3.hex(palette.light)).frame(width: 10, height: 10)
                    Circle().fill(T3.hex(palette.dark)).frame(width: 10, height: 10)
                    Text(palette.name).font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                    if selected || lightSelected || darkSelected, lightSelected != darkSelected {
                        Text(lightSelected ? "Light" : "Dark").font(.system(size: 12)).foregroundStyle(T3M.muted)
                    }
                    Spacer(minLength: 0)
                    if selected || lightSelected || darkSelected {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 16, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(T3.hex(AccentMath.bestOn(palette.dark)), T3.hex(palette.dark))
                    }
                }
                .padding(.horizontal, 4)
            }
            .padding(8)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous)
                    .strokeBorder(selected ? T3.hex(palette.dark) : T3M.border, lineWidth: selected ? 2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(palette.name) theme")
        .accessibilityHint("Sets both light and dark appearances")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// SliderRow T3 : icône, libellé, valeur, puis curseur entre deux symboles de taille.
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
                Image(systemName: icon).font(.system(size: 17)).frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                Text(label).font(MSType.body)
                Spacer()
                Text(valueLabel).font(MSType.footnote).foregroundStyle(T3M.muted).monospacedDigit()
            }
            HStack(spacing: 10) {
                Image(systemName: "textformat.size.smaller").font(.system(size: 13)).foregroundStyle(T3M.muted)
                Slider(value: $value, in: range, step: step).accessibilityLabel(label).accessibilityValue(valueLabel)
                Image(systemName: "textformat.size.larger").font(.system(size: 17)).foregroundStyle(T3M.muted)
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

/// Aperçu Terminal / Code de T3 (TerminalAppearancePreview, CodeAppearancePreview).
struct MSCodePreview: View {
    let lines: [String]
    let size: Double
    var numbered = false
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                HStack(spacing: 12) {
                    if numbered { Text("\(i + 1)").foregroundStyle(T3M.tertiary).frame(width: 18, alignment: .trailing) }
                    Text(l).foregroundStyle(T3M.fg).lineLimit(1)
                }
            }
        }
        .font(.system(size: size, design: .monospaced))
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }
}

// MARK: - Chat (SettingsFollowUpRouteScreen.tsx)

struct MobileChatSettings: View {
    @AppStorage("fondation.mobile.followUp") private var followUp = "queue"
    @AppStorage("fondation.mobile.resizeImages") private var resize = true
    @AppStorage("fondation.mobile.streamingHaptics") private var streamingHaptics = false
    @AppStorage(W4OpenThreads.key) private var openAtLastMessage = false
    @AppStorage(MobileModelPickerPrefs.style) private var modelPicker = "full"
    @AppStorage(MobileModelPickerPrefs.chipLabel) private var chipLabel = ""

    var body: some View {
        MSPage {
            MSSection("While the agent is running", footer: "Long-press Send to use the other option once.") {
                MSChoiceGroup(options: [("queue", "Queue", "Your message waits and runs after the current turn finishes."),
                                        ("steer", "Steer", "Your message reaches the agent right away, changing what it is working on.")],
                              selection: followUp) { followUp = $0 }
            }
            // [w4] T3 SettingsFollowUpRouteScreen « Opening threads », lu par le fil à son ouverture.
            MSSection("Opening threads") {
                MSSwitch(label: "Open threads at your last message",
                         hint: "Show your last message at the top with the reply below it, instead of jumping to the end.",
                         isOn: $openAtLastMessage)
            }
            MSSection("Model picker") {
                MSChoiceGroup(options: [("full", "Full", "Every provider, with favorites, recent models, and all options."),
                                        ("minimal", "Minimal", "Your current, favorite, and recent models first. More models opens the rest.")],
                              selection: modelPicker) { modelPicker = $0 }
            }
            MSSection("Model label in composer") {
                MSChoiceGroup(options: [("full", "Full", "Model name and reasoning level."),
                                        ("compact", "Compact", "Model name only."),
                                        ("icon", "Icon only", "Provider logo with a small reasoning dot.")],
                              selection: MobileModelPickerPrefs.resolvedChipLabel(chipLabel)) { chipLabel = $0 }
            }
            MSSection("Attachments", footer: "Up to 2000 px on the longest edge.") {
                MSSwitch(label: "Resize image attachments", hint: "Scale attached images to at most 2000px on the longest edge. Turn off to keep original dimensions up to 10 MB; some providers reject oversized images in long threads.", isOn: $resize)
            }
            MSSection("Feedback") {
                MSSwitch(label: "Streaming haptics", hint: "Vibrate while replies stream in.", isOn: $streamingHaptics)
            }
        }
    }
}

// MARK: - Navigation tabs (SettingsNavigationRouteScreen.tsx, iOS : pas de réordonnancement)

struct MobileNavigationTabsSettings: View {
    /// OPTIONAL_NAVIGATION_ENTRIES de T3, avec leurs icônes (NAVIGATION_TAB_ICONS).
    static let entries: [(id: String, icon: String)] = [("PRs", "arrow.triangle.pull"), ("Issues", "smallcircle.filled.circle"), ("Usage", "chart.bar.xaxis")]
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenRaw = ""
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }

    var body: some View {
        MSPage(spacing: 14) {
            MSSection("Navigation entries", footer: "Settings always stays visible.") {
                ForEach(Array(Self.entries.enumerated()), id: \.element.id) { i, e in
                    let isHidden = hidden.contains(e.id)
                    if i > 0 { MSSeparator(icon: true) }
                    HStack(spacing: MSMetrics.rowIconGap) {
                        Group {
                            if e.id == "PRs" { T3Icon(name: .pullRequests, size: 22, color: T3M.fg, strokeScale: 0.9) } else { Image(systemName: e.icon).font(.system(size: 19)) }
                        }
                        .frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                        .accessibilityHidden(true)
                        Text(e.id).font(MSType.body)
                        Spacer()
                        if isHidden { Text("Hidden").font(MSType.footnote).foregroundStyle(T3M.muted) }
                        Button { toggle(e.id) } label: {
                            Image(systemName: isHidden ? "eye.slash" : "eye").font(.system(size: 18)).frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isHidden ? "Show \(e.id)" : "Hide \(e.id)")
                    }
                    .padding(.leading, MSMetrics.hig.hPad).padding(.trailing, 6)
                    .frame(minHeight: MSMetrics.hig.minRow)
                }
            }
            MSTextButton(label: "Reset tabs") { hiddenRaw = "" }
        }
    }

    private func toggle(_ tab: String) {
        var h = hidden
        if h.contains(tab) { h.remove(tab) } else { h.insert(tab) }
        hiddenRaw = h.sorted().joined(separator: ",")
    }
}

// MARK: - Keyboard (SettingsKeyboardRouteScreen.tsx)

struct MobileKeyboardSettings: View {
    @AppStorage("fondation.mobile.enterSends") private var enterSends = false
    var body: some View {
        MSPage {
            MSSection("Return key", footer: "With a hardware keyboard.") {
                MSChoiceGroup(options: [(true, "Send message", "Return sends the message. Shift-Return inserts a new line."),
                                        (false, "Insert new line", "Return inserts a new line. Command-Return sends the message.")],
                              selection: enterSends) { enterSends = $0 }
            }
        }
    }
}

// MARK: - Voice (SettingsVoiceRouteScreen.tsx)

struct MobileVoiceSettings: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.dictation") private var dictation = true
    @AppStorage("fondation.mobile.transcribeOn") private var transcribeOn = "device"
    @State private var permission = AVAudioApplication.shared.recordPermission

    private var onDeviceAvailable: Bool {
        if #available(iOS 26.0, *) { return Locale.current.language.languageCode != nil } else { return false }
    }

    var body: some View {
        MSPage {
            MSSection { MSSwitch(label: "Enable dictation", isOn: $dictation) }
            if dictation {
                MSSection("Transcribe on") {
                    MSChoice(label: "This device", hint: "Audio stays on this device and is transcribed here.", selected: transcribeOn == "device") { transcribeOn = "device" }
                    MSChoice(label: msHostLabel(store), description: "Transcription unavailable", selected: transcribeOn == "environment", separated: true, disabled: true) {}
                }
                MSSection(footer: onDeviceAvailable ? nil : "Needs iOS 26 and a supported language.") {
                    MSRowLayout(label: "On-device transcription", detail: onDeviceAvailable ? "Ready" : "Unavailable")
                        .accessibilityElement(children: .combine)
                }
                MSSection("Microphone access", footer: permission == .denied
                          ? "Turn on microphone access for Fondation in Settings to use voice input."
                          : permission == .granted ? nil : "Allow microphone access to record and to see your microphones.") {
                    switch permission {
                    case .granted:
                        MSRowLayout(icon: "mic", label: "Microphone access", detail: "Allowed")
                    case .denied:
                        MSActionRow(icon: "gear", label: "Open Settings", chevron: false) {
                            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                        }
                    default:
                        MSActionRow(icon: "mic", label: "Allow microphone access", chevron: false) {
                            AVAudioApplication.requestRecordPermission { _ in
                                Task { @MainActor in permission = AVAudioApplication.shared.recordPermission }
                            }
                        }
                    }
                }
            }
            MSSection {
                MSLinkRow(icon: "slider.horizontal.3", label: "Advanced", hint: "Models, cloud providers, microphones, and read aloud") {
                    MobileVoiceAdvancedSettings(store: store)
                }
            }
        }
    }
}

/// « Advanced » (SettingsVoiceAdvancedRouteScreen) : micros de l'appareil et lecture à voix haute.
struct MobileVoiceAdvancedSettings: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.transcribeOn") private var transcribeOn = "device"
    @AppStorage("fondation.mobile.readAloudSpeed") private var speed = 1.0
    @AppStorage("fondation.mobile.readAloudBackground") private var background = false
    @AppStorage("fondation.mobile.readAloudSkipCode") private var skipCode = true
    @State private var inputs: [AVAudioSessionPortDescription] = []
    @State private var speaker = AVSpeechSynthesizer()
    @State private var playing = false

    var body: some View {
        MSPage {
            MSSection("Microphones", footer: "Voice input uses the first connected one.",
                      info: "Voice input uses the first connected microphone in this list. A wired or Bluetooth microphone is added by name the first time you dictate with it connected; until then it falls under Other. Swipe left on a named microphone to forget it.") {
                let rows = inputs.map { ($0.portName, kind($0.portType)) } + [("Other", "Wired or Bluetooth")]
                ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                    VStack(spacing: 0) {
                        if i > 0 { MSSeparator(icon: true) }
                        MSRowLayout(icon: i == rows.count - 1 ? "headphones" : "mic", label: r.0, detail: r.1) {
                            Image(systemName: "line.3.horizontal").foregroundStyle(T3M.muted)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(r.0), \(r.1), \(i + 1) of \(rows.count)")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                MSSection("Read aloud", footer: "Playback stops when you leave the thread.") {
                    MSRowLayout(icon: "waveform", label: "Speech provider", detail: "System voices")
                    MSSeparator(icon: true)
                    MSSliderRow(icon: "speedometer", label: "Speed", value: $speed, range: 0.5...2, step: 0.1, valueLabel: String(format: "%.1f×", speed))
                    MSSwitch(icon: "speaker.wave.2", label: "Background playback", isOn: $background, separated: true)
                    MSSwitch(icon: "chevron.left.forwardslash.chevron.right", label: "Skip code blocks", isOn: $skipCode, separated: true)
                    MSActionRow(icon: playing ? "stop.fill" : "play.fill", label: playing ? "Stop preview" : "Play preview", separated: true, chevron: false) { preview() }
                }
            }
        }
        .msPageChrome("Advanced")
        .task {
            inputs = await Task.detached(priority: .utility) { AVAudioSession.sharedInstance().availableInputs ?? [] }.value
        }
        .onDisappear { speaker.stopSpeaking(at: .immediate) }
    }

    private func preview() {
        if playing { speaker.stopSpeaking(at: .immediate); playing = false; return }
        let u = AVSpeechUtterance(string: "This is Fondation. Your agent’s response is ready to read aloud.")
        u.rate = Float(AVSpeechUtteranceDefaultSpeechRate) * Float(speed)
        speaker.speak(u)
        playing = true
        Task { try? await Task.sleep(for: .seconds(5)); playing = false }
    }

    private func kind(_ t: AVAudioSession.Port) -> String {
        switch t {
        case .builtInMic: return "Built-in"
        case .bluetoothHFP, .bluetoothLE: return "Bluetooth"
        case .headsetMic: return "Headset"
        case .usbAudio: return "USB"
        case .carAudio: return "Car"
        default: return "External"
        }
    }
}

// MARK: - Providers (SettingsProviderAccountsRouteScreen.tsx)

struct MobileProvidersSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var configs: [ProviderInstanceConfig] = []

    var body: some View {
        MSPage(spacing: 21) {
            MSSection(msHostLabel(store)) {
                if store.providers.isEmpty {
                    Text(store.isConnected ? "Configure a provider with in-app sign-in in web or desktop Settings." : "Select a connected environment.")
                        .font(MSType.body).foregroundStyle(T3M.muted).padding(16)
                }
                ForEach(Array(store.providers.enumerated()), id: \.element.id) { i, p in
                    let cfg = configs.first { $0.instanceId == p.instanceId }
                    VStack(spacing: 0) {
                        if i > 0 { MSSeparator(icon: true) }
                        HStack(spacing: MSMetrics.rowIconGap) {
                            MobileProviderLogo(provider: p.logoKey, size: 21, hint: p.label).frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                            HStack(spacing: 8) {
                                Text(p.label).font(MSType.body).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(status(p, enabled: cfg?.enabled ?? true)).font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                            if let cfg {
                                Menu {
                                    Button(cfg.enabled ? "Turn off" : "Turn on") {
                                        var c = cfg
                                        c.enabled.toggle()
                                        Task { await store.upsertProvider(c); configs = await store.fetchProviderConfigs() }
                                    }
                                    if !p.models.isEmpty {
                                        Section("Models") { ForEach(p.models, id: \.id) { m in Text(m.id == p.defaultModel ? "\(m.label) · Default" : m.label) } }
                                    }
                                } label: {
                                    Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold))
                                        .frame(width: 36, height: 36).background(Color.white.opacity(0.08), in: Circle())
                                }
                                .accessibilityLabel("\(p.label) account options")
                            }
                        }
                        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 4)
                        .frame(minHeight: MSMetrics.hig.minRow)
                    }
                }
            }
        }
        .task {
            await store.refreshProviders()
            configs = await store.fetchProviderConfigs()
        }
    }

    private func status(_ p: ProviderInstanceStatus, enabled: Bool) -> String {
        if !enabled { return "Turned off" }
        if !p.available { return "Not installed" }
        if p.driverKind == "acp", p.modelSource != nil { return p.modelStatusText }
        if p.models.isEmpty { return "Setup needed" }
        return "Signed in"
    }
}

// MARK: - Threads / Source control / Worktrees / Maintenance (SettingsServerControlsRouteScreen.tsx)

/// Texte quand aucun environnement connecté n'est sélectionné.
struct MSNoTarget: View {
    let projectSelected: Bool
    var body: some View {
        Text(projectSelected ? "Select a project with a checkout on a connected environment." : "Use the filter above to select a connected environment.")
            .font(MSType.body).foregroundStyle(T3M.muted).padding(.horizontal, MSMetrics.hig.textInset)
    }
}

/// Réglage commun à tous les projets, affiché grisé quand un projet est filtré : dit pourquoi.
let msGlobalOnlyFooter = "Applies to every project. Clear the project filter to change it."

/// Clé KV d'un réglage d'environnement, propre au projet quand le filtre en choisit un (surcharges T3).
@MainActor
func msScopedKey(_ key: String) -> String {
    MSFilter.shared.projectId.map { "project.\($0).\(key)" } ?? key
}

/// T3 `DEFAULT_SIDEBAR_AUTO_SETTLE_AFTER_DAYS`: auto-settle is on, 7 days, while the key is absent
/// (the daemon's ticker reads the same default). `""` turns it off.
let msAutoSettleDefaultDays = 7

/// Value shown while `autoSettleAfterDays` is absent: the global value for a project (its override
/// inherits it), else T3's 7 days.
@MainActor func msAutoSettleDaysDefault(_ store: FondationStoreViewModel) async -> String {
    let fallback = String(msAutoSettleDefaultDays)
    guard MSFilter.shared.projectId != nil, let data = await store.fetchKV("settings.autoSettleAfterDays") else { return fallback }
    if let s = try? JSONDecoder().decode(String.self, from: data) { return s }
    if let n = try? JSONDecoder().decode(Int.self, from: data) { return String(n) }
    return fallback
}

/// Value shown while `autoSettleMerged` is absent: the global switch for a project, else T3's `true`.
@MainActor func msAutoSettleMergedDefault(_ store: FondationStoreViewModel) async -> Bool {
    guard MSFilter.shared.projectId != nil, let data = await store.fetchKV("settings.autoSettleMerged") else { return true }
    return (try? JSONDecoder().decode(Bool.self, from: data)) ?? true
}

struct MobileThreadsSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @State private var filter = MSFilter.shared
    @State private var targets = MSSettingsTargets.shared

    /// Écrit une clé KV sur toutes les cibles (T3 writeToAll) : l'environnement connecté puis les autres.
    private func writeAll(_ key: String, _ v: some Encodable) {
        let data = (try? JSONEncoder().encode(v)) ?? Data()
        Task { await targets.writeKV(key, json: data) }
    }

    private static let workspaces: [(String, String, String?)] = [
        ("inherit", "Inherit", "Use the repository's t3.json, or the current checkout."),
        ("local", "Current checkout", "Start new threads in the existing workspace."),
        ("worktree", "New worktree", "Give each new thread a separate checkout."),
    ]
    static let modes: [(String, String, String?)] = [
        ("supervised", "Supervised", "Ask before commands and file changes."),
        ("auto_accept_edits", "Auto-accept edits", "Auto-approve edits, ask before other actions."),
        ("auto", "Auto", "Supported providers approve routine actions; others still ask."),
        ("full_access", "Full access", "Allow commands and edits without prompts."),
    ]

    var body: some View {
        let ws = msScopedKey("defaultThreadEnvMode"), inactive = msScopedKey("autoSettleAfterDays")
        MSPage(spacing: 21) {
            if store.settings == nil {
                MSNoTarget(projectSelected: filter.projectId != nil)
            } else {
                MSManagedPolicyNotice(store: store)
                MSProjectOverridesSection(store: store, keys: ["defaultThreadEnvMode", "agentBrowserAccess", "autoSettleMerged", "autoSettleAfterDays"]) {
                    prefs.loaded = false
                    Task { await prefs.load(store, bools: [msScopedKey("agentBrowserAccess"): true, "resumeAfterLimits": false, "snoozeUntilReset": false,
                                                           msScopedKey("autoSettleMerged"): await msAutoSettleMergedDefault(store)],
                                            strings: [msScopedKey("defaultThreadEnvMode"): "inherit", msScopedKey("autoSettleAfterDays"): await msAutoSettleDaysDefault(store)]) }
                }
                MSSection("Default workspace") {
                    MSChoiceGroup(options: Self.workspaces.filter { $0.0 != "inherit" || filter.projectId == nil },
                                  selection: prefs.strings[ws] ?? "inherit") { prefs.set(store, ws, $0) }
                }
                let runtime = targets.uniform(store.settings?.defaultRuntimeMode) { $0.defaultRuntimeMode }
                MSSection("Default permissions", footer: filter.projectId != nil ? msGlobalOnlyFooter : nil, trailing: {
                    if runtime.mixed { MSMixedValuesLabel(projectSelected: filter.projectId != nil) }
                }) {
                    MSChoiceGroup(options: Self.modes, selection: runtime.value, disabled: filter.projectId != nil) { v in
                        guard var s = store.settings else { return }
                        s.defaultRuntimeMode = v
                        Task { await store.saveSettings(s); await targets.writeSettings { $0.defaultRuntimeMode = v } }
                    }
                }
                let streaming = targets.uniform(store.settings?.streamReasoning) { $0.streamReasoning }
                MSSection("Response streaming", footer: filter.projectId != nil ? msGlobalOnlyFooter : nil, trailing: {
                    if streaming.mixed { MSMixedValuesLabel(projectSelected: filter.projectId != nil) }
                }) {
                    MSChoiceGroup(options: [(false, "After the turn", "Show the answer when the agent finishes."),
                                            (true, "Finished paragraphs", "Show each paragraph or code block as it completes.")],
                                  selection: streaming.value, disabled: filter.projectId != nil) { v in
                        guard var s = store.settings else { return }
                        s.streamReasoning = v
                        Task { await store.saveSettings(s); await targets.writeSettings { $0.streamReasoning = v } }
                    }
                }
                if filter.projectId == nil { MobileTitleGenerationSection(store: store) }
                MSSection("Preview browser") {
                    MSSwitch(icon: "globe", label: "Agent browser access", subtitle: MSManagedPolicy.shared.subtitle("agentBrowserAccess"), hint: "Allow agents to use the in-app preview browser.", isOn: prefs.bool(store, msScopedKey("agentBrowserAccess")), disabled: MSManagedPolicy.shared.locked("agentBrowserAccess"))
                }
                if filter.projectId == nil {
                    MSSection("Usage limits", footer: "You can cancel auto-resume in each thread.") {
                        // [ios-screens] T3 ListToggleRow + uniformMobileSetting : « Mixed » quand les environnements diffèrent.
                        ForEach([("resumeAfterLimits", "Resume after usage limits", "Automatically resume threads when their usage limits reset. You can cancel auto-resume in each thread."),
                                 ("snoozeUntilReset", "Snooze until limits reset", "Snooze threads until their usage limits reset. Enable auto-resume to continue the agent after the reset.")], id: \.0) { k, label, sub in
                            let local = prefs.bool(store, k)
                            let mixed = targets.remotes.contains { targets.kvBool($0, k, default: false) != local.wrappedValue }
                            MobileScreensListToggleRow(icon: "clock", label: label, hint: sub, value: mixed ? nil : local.wrappedValue, separated: k != "resumeAfterLimits") { v in
                                local.wrappedValue = v
                                Task { await targets.writeKV(k, json: (try? JSONEncoder().encode(v)) ?? Data("false".utf8)) }
                            }
                        }
                    }
                }
                MSSection("Auto-settle") {
                    let merged = msScopedKey("autoSettleMerged")
                    MSSwitch(icon: "arrow.triangle.branch", label: "Auto-settle merged threads", isOn: Binding(
                        get: { prefs.values[merged] ?? true },
                        set: { prefs.bool(store, merged).wrappedValue = $0; writeAll(merged, $0) }))
                    MSSwitch(icon: "clock", label: "Auto-settle inactive threads", isOn: Binding(
                        get: { (prefs.strings[inactive] ?? "") != "" },
                        set: { let v = $0 ? String(msAutoSettleDefaultDays) : ""; prefs.set(store, inactive, v); writeAll(inactive, v) }), separated: true)
                    if let days = Int(prefs.strings[inactive] ?? "") {
                        MSSeparator(icon: true)
                        HStack(spacing: MSMetrics.rowIconGap) {
                            Color.clear.frame(width: MSMetrics.rowIcon, height: 1)
                            Text("Inactive days").font(MSType.body)
                            Spacer()
                            Stepper(value: Binding(get: { days }, set: { prefs.set(store, inactive, String(max(1, $0))); writeAll(inactive, String(max(1, $0))) }), in: 1...90) {
                                Text("\(days)").font(MSType.body).monospacedDigit()
                            }
                            .fixedSize()
                            // T3 AutoSettleDaysField : « Days before auto-settle », valeur « N day(s) ».
                            .accessibilityLabel("Days before auto-settle")
                            .accessibilityValue(days == 1 ? "1 day" : "\(days) days")
                        }
                        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
                        .frame(minHeight: MSMetrics.hig.minRow)
                    }
                }
                MSAutoSettleAcrossEnvironments(store: store, prefs: prefs)
            }
        }
        .alert("Could not save settings", isPresented: Binding(get: { targets.saveFailure != nil }, set: { if !$0 { targets.saveFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(targets.saveFailure ?? "") }
        .task(id: "\(filter.projectId ?? "")|\(filter.allEnvironments)") {
            await targets.load(store: store, keys: [msScopedKey("autoSettleMerged"), msScopedKey("autoSettleAfterDays"), "resumeAfterLimits", "snoozeUntilReset"])
            await store.refreshSettings()
            prefs.loaded = false
            await prefs.load(store, bools: [msScopedKey("agentBrowserAccess"): true, "resumeAfterLimits": false, "snoozeUntilReset": false,
                                            msScopedKey("autoSettleMerged"): await msAutoSettleMergedDefault(store)],
                             strings: [ws: "inherit", inactive: await msAutoSettleDaysDefault(store)])
        }
    }
}

// MARK: - Scheduled tasks (SettingsScheduledTasksRouteScreen.tsx)

struct MobileScheduledTasksSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var filter = MSFilter.shared
    @State private var editing: String?
    @State private var creating = false
    @State private var confirmDelete: ScheduledTask?
    @State private var options: [String: MSTaskOptions] = [:]
    /// Tâche webhook dont on lit les livraisons (T3 « Deliveries »).
    @State private var deliveriesFor: String?
    /// T3 « Loading tasks… » : la première lecture de la liste n'a pas encore répondu.
    @State private var listLoaded = false
    /// [ios-parity2] Erreur du dernier lancement par tâche (kv schedule.<id>.last_error).
    @State private var lastErrors: [String: String] = [:]

    private var tasks: [ScheduledTask] {
        store.schedules.filter { filter.projectId == nil || $0.projectId == filter.projectId }
    }

    private func loadOptions() async {
        var map: [String: MSTaskOptions] = [:]
        for t in store.schedules {
            if let o = await MSTaskOptions.load(store, t.id) { map[t.id] = o }
        }
        options = map
        var errors: [String: String] = [:]
        for t in store.schedules { if let e = await store.scheduleLastError(t.id) { errors[t.id] = e } }
        lastErrors = errors
    }

    var body: some View {
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        lifecycle(chrome(page))
    }

    private var page: some View {
        MSPage(spacing: 17.5) {
            // T3 : aucun environnement connecté (la copie locale du shell ne compte pas).
            if !store.isConnected {
                MSNote("Connect an environment to view and create scheduled tasks.")
            } else if let pid = filter.projectId, store.shell?.projects.contains(where: { $0.id == pid }) == false {
                // T3 : le projet du filtre n'a de checkout sur aucun environnement connecté.
                MSNote("No environments match these filters. Change the filter above.")
            } else {
                tasksSection
            }
        }
    }

    private var tasksSection: some View {
        let rows: [(offset: Int, element: ScheduledTask)] = Array(tasks.enumerated())
        let emptyText: String = filter.projectId == nil ? "No scheduled tasks yet." : "No tasks in this project."
        return MSSection(msHostLabel(store), titleIcon: "laptopcomputer") {
            if !listLoaded && store.schedules.isEmpty {
                Text("Loading tasks…")
                    .font(MSType.body).foregroundStyle(T3M.muted).padding(.horizontal, 16).padding(.vertical, 12)
            } else if tasks.isEmpty {
                Text(emptyText)
                    .font(MSType.body).foregroundStyle(T3M.muted).padding(.horizontal, 16).padding(.vertical, 12)
            }
            ForEach(rows, id: \.element.id) { i, t in
                taskRow(i, t)
            }
        }
    }

    private func taskRow(_ i: Int, _ t: ScheduledTask) -> some View {
        let described: String = MSTaskText.describe(t, options[t.id])
        let subtitle: String = t.enabled ? described : "\(described) · Paused"
        return VStack(spacing: 0) {
            if i > 0 { MSSeparator() }
            HStack(alignment: .top, spacing: 4) {
                Button { editing = t.id } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.title).font(MSType.body).foregroundStyle(T3M.fg).lineLimit(1)
                        Text(subtitle)
                            .font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(2)
                        // [ios-parity2] T3 : échec du dernier lancement, sinon la prochaine exécution.
                        if let e = lastErrors[t.id] {
                            Text("Last run failed: \(e)").font(MSType.footnote).foregroundStyle(T3M.danger).lineLimit(2)
                        } else if t.enabled, let next = MSTaskNextRun.next(t, options[t.id]) {
                            Text(MSTaskNextRun.format(next)).font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit \(t.title)")
                Menu { taskMenu(t) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 17)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Actions for \(t.title)")
            }
            .padding(.leading, MSMetrics.hig.hPad).padding(.trailing, 6).padding(.vertical, MSMetrics.hig.vPad)
        }
    }

    @ViewBuilder private func taskMenu(_ t: ScheduledTask) -> some View {
        Button("Edit") { editing = t.id }
        if let tid = t.lastThreadId { Button("Open thread") { store.selectedThreadId = tid } }
        Button(t.enabled ? "Pause" : "Resume") {
            Task { report("Could not update task", await store.setScheduleEnabledReporting(t, enabled: !t.enabled)) }
        }
        if t.cronExpr != "webhook" && options[t.id]?.mode != "webhook" {
            Button("Run now") { Task { report("Could not run task", await store.runScheduleReporting(t.id)); await loadOptions() } }
        }
        else { Button("Deliveries") { deliveriesFor = t.id } }
        Button("Delete", role: .destructive) { confirmDelete = t }
    }

    /// [ios-parity2] T3 Alert.alert(title, error) après une action refusée par l'environnement.
    private func report(_ title: String, _ failure: String?) {
        let forced = MobileThreadB2Test.on("schedule-fail") ? "The environment refused the request." : nil
        if let message = failure ?? forced { MobileThreadPRLinks.alert(title, message) }
    }

    private func chrome<V: View>(_ content: V) -> some View {
        content
            .navigationTitle("Scheduled tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { MSFilterMenu(store: store) }
                ToolbarItem(placement: .topBarTrailing) {
                    // T3 : le bouton reste actif ; le formulaire dit pourquoi aucune tâche ne peut être créée.
                    Button { creating = true } label: { Image(systemName: "plus").foregroundStyle(T3M.fg) }
                        .accessibilityLabel("New task")
                }
            }
            .navigationDestination(isPresented: $creating) { MobileSettingsTaskEditor(store: store, task: nil).modifier(MobileHidesDock()) }
            .navigationDestination(item: $editing) { id in editorFor(id) }
            .navigationDestination(item: $deliveriesFor) { id in
                if let t = store.schedules.first(where: { $0.id == id }) {
                    MobileSettingsTaskDeliveries(store: store, task: t).modifier(MobileHidesDock())
                }
            }
    }

    private func editorFor(_ id: String) -> some View {
        let task: ScheduledTask? = store.schedules.first { $0.id == id }
        return MobileSettingsTaskEditor(store: store, task: task).modifier(MobileHidesDock())
    }

    private var confirmDeleteShown: Binding<Bool> {
        Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })
    }

    private var reloadKey: String {
        store.schedules.map(\.id).joined(separator: ",") + "|\(store.isConnected)"
    }

    private func lifecycle<V: View>(_ content: V) -> some View {
        content
            .alert("Delete task?", isPresented: confirmDeleteShown, presenting: confirmDelete) { t in
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { Task { report("Could not delete task", await store.deleteScheduleReporting(t.id)) } }
            } message: { t in Text(t.title) }
            .task(id: reloadKey) {
                if store.schedules.isEmpty { await store.refreshAdminData() }
                await loadOptions()
            }
            .onAppear { Task { await store.refreshAdminData(); listLoaded = true; await loadOptions() } }
    }
}

/// Libellés de cadence (scheduledTaskPresentation.ts).
enum MSSchedule {
    static func describe(_ t: ScheduledTask) -> String {
        if let c = t.cronExpr { return c == "webhook" ? "On webhook" : "Cron \(c)" }
        return interval(t.intervalSecs)
    }

    /// T3 formatScheduledTaskInterval : unités semaine, jour, heure, minute, seconde, composées
    /// ("Every 1 day 2 hours"), forme courte quand l'intervalle vaut exactement une unité.
    /// Un intervalle nul n'existe pas chez T3 (everyMs > 0, 1 min au moins à l'enregistrement, refusé
    /// aussi par le démon) ; une ancienne tâche à 0 ne part jamais (planificateur), d'où "Never".
    static func interval(_ secs: UInt64) -> String {
        guard secs > 0 else { return "Never" }
        let units: [(UInt64, String, String)] = [(604_800, "Every week", "week"), (86_400, "Every day", "day"),
                                                 (3_600, "Every hour", "hour"), (60, "Every minute", "minute"), (1, "Every second", "second")]
        var remaining = secs
        var parts: [String] = []
        for (size, every, unit) in units {
            let count = remaining / size
            if count == 0 { continue }
            if count == 1 && remaining == secs && remaining == size { return every }
            parts.append("\(count) \(unit)\(count == 1 ? "" : "s")")
            remaining %= size
        }
        return "Every \(parts.joined(separator: " "))"
    }
}

// MARK: - Projects (SettingsProjectOverviewRouteScreen.tsx)

struct MobileProjectsSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var filter = MSFilter.shared

    var body: some View {
        if let id = filter.projectId, let p = store.shell?.projects.first(where: { $0.id == id }) {
            MobileProjectOverview(store: store, project: p)
        } else if filter.projectId != nil {
            // [w4] T3 SettingsProjectOverview : projet choisi sans checkout sur les environnements filtrés.
            MSPage { Text("This project has no checkout on the selected connected environments. Change the filter above.").font(MSType.body).foregroundStyle(T3M.muted).lineSpacing(MSType.bodyLineSpacing).padding(.horizontal, MSMetrics.hig.textInset) }
        } else {
            MSPage { Text("Choose a project with the filter above to manage its name, checkouts and removal.").font(MSType.body).foregroundStyle(T3M.muted).lineSpacing(MSType.bodyLineSpacing).padding(.horizontal, MSMetrics.hig.textInset) }
        }
    }
}

// MARK: - Source control & issues

/// Réponse de /api/source-control/discovery (module scm_discovery de fondationd).
struct MSSourceControlDiscovery: Decodable {
    struct Host: Decodable { let kind: String; let label: String; let available: Bool; let version: String?; let summary: String }
    struct Tracker: Decodable { let kind: String; let label: String; let summary: String }
    let sourceControlProviders: [Host]
    let issueTrackers: [Tracker]
    enum CodingKeys: String, CodingKey { case sourceControlProviders = "source_control_providers", issueTrackers = "issue_trackers" }

    static func fetch(_ base: URL) async -> MSSourceControlDiscovery? {
        var req = URLRequest(url: base.appendingPathComponent("api/source-control/discovery"))
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(MSSourceControlDiscovery.self, from: data)
    }
}

struct MobileSourceControlSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @State private var filter = MSFilter.shared
    @State private var discovery: MSSourceControlDiscovery?
    @State private var failed = false
    @State private var targets = MSSettingsTargets.shared
    @State private var remoteDiscoveries: [(MSRemoteTarget, MSSourceControlDiscovery)] = []

    private static let hostIcons: [String: String] = ["github": "chevron.left.forwardslash.chevron.right", "origin": "cube", "gitlab": "flame",
                                                      "gitcafe": "cup.and.saucer", "forgejo": "arrow.triangle.branch", "bitbucket": "shippingbox",
                                                      "azure": "cloud", "linear": "circle.lefthalf.filled", "jira": "square.stack.3d.up"]

    var body: some View {
        MSPage(spacing: 21) {
            MSManagedPolicyNotice(store: store)
            if filter.projectId == nil {
                if let d = discovery {
                    // T3 : « · <environnement> » dans le titre dès que plusieurs environnements sont ciblés.
                    let suffix = targets.remotes.isEmpty ? "" : " · \(msHostLabel(store))"
                    MSSection("Source control providers\(suffix)") {
                        ForEach(Array(d.sourceControlProviders.enumerated()), id: \.element.kind) { i, h in
                            if MSHostCredentials.of(h.kind) != nil {
                                MSManagedProviderRow(icon: Self.hostIcons[h.kind] ?? "arrow.triangle.branch", label: h.label, detail: h.available ? h.version : nil,
                                                     description: h.summary, ready: h.available, separated: i > 0,
                                                     toggleLabel: "Offer \(h.label) when adding or publishing a project",
                                                     isOn: prefs.bool(store, "offerHost.\(h.kind)")) {
                                    MobileSourceControlProviderPage(store: store, kind: h.kind, label: h.label, environmentLabel: msHostLabel(store))
                                }
                            } else {
                                MSProviderRow(icon: Self.hostIcons[h.kind] ?? "arrow.triangle.branch", label: h.label, detail: h.available ? h.version : nil,
                                              description: h.summary, ready: h.available, separated: i > 0,
                                              toggleLabel: "Offer \(h.label) when adding or publishing a project",
                                              isOn: prefs.bool(store, "offerHost.\(h.kind)"))
                            }
                        }
                    }
                    MSSection("Issue trackers\(suffix)") {
                        ForEach(Array(d.issueTrackers.enumerated()), id: \.element.kind) { i, t in
                            MSLinkRow(icon: Self.hostIcons[t.kind], label: t.label, value: MSTrackerCredential.summary(t.kind), separated: i > 0) {
                                MobileIssueTrackerPage(store: store, kind: t.kind, label: t.label)
                            }
                        }
                    }
                    ForEach(remoteDiscoveries, id: \.0.id) { env, rd in
                        MSSection("Source control providers · \(env.label)") {
                            ForEach(Array(rd.sourceControlProviders.enumerated()), id: \.element.kind) { i, h in
                                MSProviderRow(icon: Self.hostIcons[h.kind] ?? "arrow.triangle.branch", label: h.label, detail: h.available ? h.version : nil,
                                              description: h.summary, ready: h.available, separated: i > 0,
                                              toggleLabel: "Offer \(h.label) when adding or publishing a project",
                                              isOn: .constant(h.kind != "github"))
                            }
                        }
                    }
                } else if failed {
                    MSSection("Source control providers", footer: "Could not scan this environment.") {
                        MSTextButton(label: "Scan again", fullWidth: true) { Task { await scan() } }
                    }
                } else {
                    MSNote("Checking…")
                }
            }
            MSSection("Pull requests") {
                MSSwitch(icon: "arrow.triangle.merge", label: "Remove agent credits when merging", subtitle: MSManagedPolicy.shared.subtitle("removeAgentCredits"), hint: "Remove recognized agent credits from merge and squash messages on hosts that support it, keeping human co-authors. Includes auto-merge. Excludes merge queues, stack merges, and existing commits.", isOn: prefs.bool(store, msScopedKey("removeAgentCredits")), disabled: MSManagedPolicy.shared.locked("removeAgentCredits"))
            }
            MSSection("Default branch") {
                MSSwitch(icon: "arrow.down.circle", label: "Automatically pull", subtitle: MSManagedPolicy.shared.subtitle("autoPullDefault"), hint: "Keep the default branch current when there are no local changes.", isOn: prefs.bool(store, msScopedKey("autoPullDefault")), disabled: MSManagedPolicy.shared.locked("autoPullDefault"))
            }
            MSSection("Clones", footer: filter.projectId != nil ? msGlobalOnlyFooter : "Uses github.com/owner/repo folders, like ghq.") {
                MSSwitch(icon: "folder", label: "Clone into host folders", hint: "Clones go to github.com/owner/repo under the Add project folder, like ghq.", isOn: prefs.bool(store, "cloneHostFolders"), disabled: filter.projectId != nil)
            }
        }
        .task(id: filter.projectId) {
            prefs.loaded = false
            var bools: [String: Bool] = [msScopedKey("removeAgentCredits"): false, msScopedKey("autoPullDefault"): true, "cloneHostFolders": false]
            for k in ["github", "origin", "gitlab", "gitcafe", "forgejo", "bitbucket", "azure"] { bools["offerHost.\(k)"] = k != "github" }
            await prefs.load(store, bools: bools)
            if discovery == nil { await scan() }
            await targets.load(store: store, keys: [])
            var rds: [(MSRemoteTarget, MSSourceControlDiscovery)] = []
            for t in targets.remotes { if let d = await MSSourceControlDiscovery.fetch(t.url) { rds.append((t, d)) } }
            remoteDiscoveries = rds
        }
    }

    private static var scanFailedOnce = false

    private func scan() async {
        failed = false
        // Réglage de test `scan-fail` : la découverte échoue (« Could not scan this environment. »).
        // Le premier scan seulement échoue : « Scan again » relance une vraie découverte.
        let forceFail = MSTest.on("scan-fail") && !Self.scanFailedOnce
        if forceFail { Self.scanFailedOnce = true }
        discovery = forceFail ? nil : await MSSourceControlDiscovery.fetch(store.baseURL)
        failed = discovery == nil
    }
}

/// SettingsProviderRow : marque + point d'état, nom en gras, version, résumé, interrupteur.
struct MSProviderRow: View {
    let icon: String
    let label: String
    let detail: String?
    let description: String
    let ready: Bool
    let separated: Bool
    let toggleLabel: String
    @Binding var isOn: Bool
    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator(icon: true) }
            HStack(spacing: 12) {
                HStack(spacing: MSMetrics.rowIconGap) {
                    Image(systemName: icon).font(.system(size: 17)).frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
                    Text(label).font(MSType.body).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(ready ? (detail ?? "") : "Not installed").font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityHint(description)
                Toggle(toggleLabel, isOn: $isOn).labelsHidden().tint(T3M.primary).accessibilityLabel(toggleLabel)
            }
            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
            .frame(minHeight: MSMetrics.hig.minRow)
        }
    }
}

// MARK: - Worktrees

struct MobileWorktreesSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @State private var filter = MSFilter.shared
    private let submodules: [(String, String, String?)] = [
        ("inherit", "Inherit", "Use the repository's t3.json, or initialize recursively."),
        ("recursive", "Recursive", "Initialize nested submodules too."),
        ("top-level", "Top level only", "Skip submodules declared inside other submodules."),
        ("none", "Skip", "Leave submodules empty for a setup script."),
    ]
    private let naming: [(String, String, String?)] = [
        ("static", "Static prefix", "Add your prefix to the generated branch name."),
        ("semantic", "Semantic prefix", "Let the model choose feat/, fix/, refactor/, or another prefix."),
        ("custom", "Custom instructions", "Generate the complete name with no added prefix or suffix."),
    ]

    var body: some View {
        let sub = msScopedKey("worktreeSubmodules"), mode = msScopedKey("branchNamingMode")
        let prefix = msScopedKey("branchNamePrefix"), instr = msScopedKey("branchNameInstructions")
        MSPage(spacing: 21) {
            MSManagedPolicyNotice(store: store)
            MSProjectOverridesSection(store: store, keys: ["worktreeFromRemote", "worktreeSubmodules", "branchNamingMode", "branchNamePrefix", "branchNameInstructions"]) {
                prefs.loaded = false
                Task { await prefs.load(store, bools: [msScopedKey("worktreeFromRemote"): true],
                                        strings: [msScopedKey("worktreeSubmodules"): "inherit", msScopedKey("branchNamingMode"): "static",
                                                  msScopedKey("branchNamePrefix"): "fondation/", msScopedKey("branchNameInstructions"): ""]) }
            }
            MSSection("New worktrees") {
                MSSwitch(icon: "arrow.triangle.branch", label: "Start from remote", subtitle: MSManagedPolicy.shared.subtitle("worktreeFromRemote"), hint: "Uses the latest commit of the base branch’s tracked remote branch, even if its name differs. Otherwise uses the same-named branch on origin. Uses your local branch if that remote branch is missing.", isOn: prefs.bool(store, msScopedKey("worktreeFromRemote")), disabled: MSManagedPolicy.shared.locked("worktreeFromRemote"))
            }
            MSSection("Worktree submodules") {
                MSChoiceGroup(options: submodules.filter { $0.0 != "inherit" || filter.projectId == nil }, selection: prefs.strings[sub] ?? "inherit") { prefs.set(store, sub, $0) }
            }
            MSSection("Worktree branch naming", footer: prefs.strings[mode] == "static" ? "Example: fondation/ gives fondation/add-search." : nil) {
                MSChoiceGroup(options: naming, selection: prefs.strings[mode] ?? "static") { prefs.set(store, mode, $0) }
                if prefs.strings[mode] == "static" {
                    MSSeparator()
                    TextField(mixedPrefix ? "Mixed" : "No prefix", text: mixedBinding(prefix, mixed: mixedPrefix))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(.horizontal, 12).frame(minHeight: 40)
                        .msInnerField()
                        .accessibilityLabel("Branch prefix")
                        .accessibilityHint("Use fondation or fondation/ for fondation/add-search. Leave empty for no prefix.")
                        .padding(MSMetrics.innerPad)
                } else if prefs.strings[mode] == "custom" {
                    MSSeparator()
                    VStack(alignment: .leading, spacing: 0) {
                        TextField(mixedInstructions ? "Mixed. Enter instructions for all selected targets." : "Use julius/ followed by the issue ID and a short description.",
                                  text: mixedBinding(instr, mixed: mixedInstructions), axis: .vertical)
                            .lineLimit(4...8)
                            .padding(12)
                            .msInnerField()
                            .accessibilityLabel("Branch naming instructions")
                            .accessibilityHint("Append instructions to the naming prompt.")
                    }
                    .padding(MSMetrics.innerPad)
                }
            }
        }
        .task(id: filter.projectId) {
            prefs.loaded = false
            await prefs.load(store, bools: [msScopedKey("worktreeFromRemote"): true],
                             strings: [sub: "inherit", mode: "static", prefix: "fondation/", instr: ""])
            await targets.load(store: store, keys: [msScopedKey("branchNamePrefix"), msScopedKey("branchNameInstructions")])
        }
    }

    @State private var targets = MSSettingsTargets.shared
    /// T3 BranchNamingSettings : valeurs différentes entre les cibles sélectionnées (« Mixed »).
    private func mixed(_ key: String, default d: String) -> Bool {
        let local = prefs.strings[key] ?? d
        return targets.remotes.contains { targets.kvString($0, key, default: d) != local }
    }
    private var mixedPrefix: Bool { mixed(msScopedKey("branchNamePrefix"), default: "fondation/") }
    private var mixedInstructions: Bool { mixed(msScopedKey("branchNameInstructions"), default: "") }

    /// Champ vide tant que les cibles diffèrent ; une saisie s'écrit sur toutes les cibles.
    private func mixedBinding(_ key: String, mixed: Bool) -> Binding<String> {
        let local = prefs.string(store, key)
        return Binding(get: { mixed ? "" : local.wrappedValue }, set: { v in
            local.wrappedValue = v
            if !targets.remotes.isEmpty {
                Task { await targets.writeKV(key, json: (try? JSONEncoder().encode(v)) ?? Data()) }
            }
        })
    }
}

// MARK: - Maintenance

struct MobileMaintenanceSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @State private var filter = MSFilter.shared
    var body: some View {
        let projectWide = filter.projectId != nil
        MSPage(spacing: 21) {
            MSManagedPolicyNotice(store: store)
            if !projectWide {
                MSDatabaseStorageNotice(store: store)
                MSSection("Manage environments") {
                    MSLinkRow(icon: "server.rack", label: msHostLabel(store), hint: "Server and provider updates") {
                        MobileSettingsEnvironmentDetail(store: store)
                    }
                }
            }
            MSSection("Updates", footer: projectWide ? "Check provider updates and Keep awake apply to every project. Select All projects to change them." : nil) {
                MSSwitch(icon: "arrow.clockwise", label: "Check provider updates",
                         subtitle: MSManagedPolicy.shared.subtitle("checkProviderUpdates"), hint: "Check installed provider CLIs for newer versions and fetch model catalog updates. When off, new models may not appear.",
                         isOn: prefs.bool(store, "checkProviderUpdates"), disabled: projectWide || MSManagedPolicy.shared.locked("checkProviderUpdates"))
                MSSwitch(icon: "arrow.uturn.forward", label: "Resume after restart", subtitle: MSManagedPolicy.shared.subtitle("continueAfterRestart"), hint: "Resume interrupted turns after an update, crash or restart. Off: the turn shows Retry.",
                         isOn: prefs.bool(store, msScopedKey("continueAfterRestart")), separated: true, disabled: MSManagedPolicy.shared.locked("continueAfterRestart"))
                MSSwitch(icon: "bolt.circle", label: "Keep awake while agents work",
                         subtitle: MSManagedPolicy.shared.subtitle("keepAwakeWhileWorking"), hint: "Stop the computer from sleeping while agents work. Closing a laptop lid still sleeps it.",
                         isOn: Binding(get: { store.settings?.keepAwakeWhileWorking ?? false },
                                       set: { v in guard var s = store.settings else { return }; s.keepAwakeWhileWorking = v; Task { await store.saveSettings(s) } }),
                         separated: true, disabled: store.settings == nil || projectWide || MSManagedPolicy.shared.locked("keepAwakeWhileWorking"))
            }
        }
        .task(id: filter.projectId) {
            await store.refreshSettings()
            prefs.loaded = false
            await prefs.load(store, bools: ["checkProviderUpdates": true, msScopedKey("continueAfterRestart"): true])
            await MSSettingsTargets.shared.load(store: store, keys: [])
        }
    }
}

// MARK: - Labs (ThreadSettingsSections.tsx SettingsLabsRouteScreen)

struct MobileLabsSettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var prefs = MSServerPrefs()
    @AppStorage("fondation.mobile.boringSidebar") private var boringSidebar = true
    /// [guest] Labs > Guest links, tenu par le démon (guest_share.rs) : couper met fin à tous les liens.
    @State private var guestLinks = false
    private let feedback: [(String, String, String?)] = [
        ("off", "Off", "Agents send no feedback to the Fondation team."),
        ("on-request", "When I ask", "When you ask, you see a short report and send it if you approve."),
        ("auto", "Automatic", "Agents also report Fondation problems they hit on their own."),
    ]
    /// [w4] T3 labsWarningAccepted : avertissement avant la première ouverture.
    @AppStorage("fondation.mobile.labsWarningAccepted") private var labsAccepted = false

    var body: some View {
        if labsAccepted { labsPage } else { W4LabsWarning { withAnimation { labsAccepted = true } } }
    }

    @ViewBuilder private var labsPage: some View {
        let host = msHostLabel(store)
        MSPage(spacing: 21) {
            MSSection("Sidebar") {
                MSSwitch(icon: "folder", label: "Group chats by project", hint: "Chats without a project first, then each project with its latest chats. Pinned threads stay on top, and Snoozed and Settled stay below.", isOn: $boringSidebar)
            }
            if store.shell != nil {
                MSSection("Beta: Thread groups", info: "Long-press a thread. Choose More → Add to group, or More → Group if already grouped. Forks and agent-started threads join automatically. Subagents stay separate.") {
                    MSSwitch(icon: "square.grid.2x2", label: host, isOn: prefs.bool(store, "threadGroupsEnabled"))
                }
                VStack(alignment: .leading, spacing: 12) {
                    MSSection("Beta: Guest links", footer: "Needs Fondation Connect. Turning it off stops every guest link.",
                              info: "Share a thread with a guest who watches it live in a browser and sends messages you approve. Needs Fondation Connect: sign in and link this machine in Sharing & access. Turning it off stops every guest link.") {
                        MSSwitch(icon: "person.badge.plus", label: host, isOn: Binding(get: { guestLinks }, set: { on in
                            guestLinks = on
                            Task { try? await store.setGuestShareEnabled(on) }
                        }))
                    }
                }
                .task { if let st = try? await store.guestShareSettings() { guestLinks = st.enabled } }
                MSSection("Beta: Fast worktree checkout", footer: "Turning it off deletes the cache.",
                          info: "On a Mac, clone new worktrees from a checkout cached in the Fondation home folder instead of writing every file. Uses Git’s normal checkout when it can’t. Turning it off deletes the cache.") {
                    MSSwitch(icon: "bolt.circle", label: host, isOn: prefs.bool(store, "fastWorktreeCheckout"))
                }
                MSSection("Beta: Background compaction",
                          info: "Prepare context while the agent works with Codex, Claude, Pi, OpenCode 1.x. In Codex tests, pauses fell from 7–8 seconds to about 20 ms. Codex requires remote compaction v2 and applies changes on the next turn.") {
                    MSSwitch(icon: "arrow.down.right.and.arrow.up.left", label: host, isOn: prefs.bool(store, "backgroundCompaction"))
                }
                MSSection("Beta: Agent feedback", footer: "Reports go to the Fondation team.",
                          info: "Reports go to the Fondation team. A report you ask for is shown to you first in a card, with an outline of recent turns. Turn on Include the conversation there to add the messages of the turns the report is about.") {
                    MSChoiceGroup(options: feedback, selection: prefs.strings["agentFeedback"] ?? "off") { prefs.set(store, "agentFeedback", $0) }
                }
            }
        }
        .task { await prefs.load(store, bools: ["threadGroupsEnabled": false, "fastWorktreeCheckout": false, "backgroundCompaction": false], strings: ["agentFeedback": "off"]) }
    }
}

// MARK: - About (SettingsAboutRouteScreen.tsx)

struct MobileAboutSettings: View {
    @Bindable var store: FondationStoreViewModel
    @UIModeSetting private var uiMode // [ui-mode]
    private var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return b.map { "\(v) (\($0))" } ?? v
    }
    var body: some View {
        MSPage(spacing: 21) {
            // [ui-mode] Simple by default; on: the full T3-parity interface (FondationKit UIMode).
            MSSection("Interface", footer: UIMode.toggleDetail) {
                MSSwitch(icon: "slider.horizontal.3", label: UIMode.toggleTitle, isOn: $uiMode)
            }
            MSSection("App") {
                // Plan, 3.3 : Licenses, Privacy policy, Version en mode simple ; stockage, diagnostics et
                // Labs en mode avancé (Data & storage les reprend aussi).
                if uiMode == .advanced {
                    MSLinkRow(icon: "internaldrive", label: "Client Storage") { MobileClientStorage(store: store) }
                    MSLinkRow(icon: "stethoscope", label: "Diagnostics", separated: true) { MobileSettingsDiagnostics(store: store) }
                    MSLinkRow(icon: "flask", label: "Labs", separated: true) { MobileLabsSettings(store: store).msPageChrome("Labs") }
                }
                MSLinkRow(icon: "doc.on.doc", label: "Open source licenses", separated: uiMode == .advanced) { MobileLicensesPage() }
                MSSeparator(icon: true)
                MSLegalRow(store: store)
                MSSeparator(icon: true)
                MSRowLayout(icon: "info.circle", label: "Version", detail: version)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Version \(version)")
            }
        }
    }
}

/// « Client Storage » (SettingsClientStorageRouteScreen) : préférences gardées sur l'appareil, remise à zéro confirmée.
struct MobileClientStorage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var bytes: Int?
    @State private var confirmEnv = false
    @State private var confirmAll = false
    @State private var clearing = false
    @State private var unavailable = false
    private var host: String { msHostLabel(store) }
    private var size: String { ByteCountFormatter.string(fromByteCount: Int64(bytes ?? 0), countStyle: .file) }
    var body: some View {
        MSPage(spacing: 21) {
            MSSection("Environment caches") {
                if unavailable {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 28)).foregroundStyle(T3M.muted)
                        Text("Storage unavailable").font(MSType.body)
                        Text("Client storage is temporarily unavailable. Try again after restarting the app.").font(MSType.footnote).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 32)
                    .accessibilityElement(children: .combine)
                } else if bytes == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Inspecting cached data…").font(MSType.footnote).foregroundStyle(T3M.muted)
                    }.frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 32)
                } else if (bytes ?? 0) > 0 {
                    MSActionRow(icon: "laptopcomputer", label: host, value: size, disabled: clearing, danger: true, chevron: false) { confirmEnv = true }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle").font(.system(size: 28)).foregroundStyle(T3M.muted)
                        Text("No cached data").font(MSType.body)
                    }.frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 32)
                }
            }
            MSSection("Actions", footer: "Connections, credentials and preferences stay.") {
                MSActionRow(icon: "trash", label: bytes == nil ? "Clear caches" : "Clear \(size)", disabled: clearing || (bytes ?? 0) == 0, danger: true, chevron: false) { confirmAll = true }
            }
        }
        .msPageChrome("Client Storage")
        .alert("Clear cache for \(host)?", isPresented: $confirmEnv) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Cache", role: .destructive) { clear() }
        } message: { Text("This removes offline threads, server metadata, and cached branches for this environment. The saved connection and credentials stay intact.") }
        .alert("Clear all client caches?", isPresented: $confirmAll) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All Caches", role: .destructive) { clear() }
        } message: { Text("This removes offline data for every environment. Connections, credentials, account data, and app preferences stay intact.") }
        .task { await load() }
    }
    private func load() async {
        // Réglage de test `storage-unavailable` : le stockage client ne répond pas.
        if MSTest.on("storage-unavailable") { unavailable = true; return }
        let n = await Task.detached(priority: .utility) { msClientCacheBytes() }.value
        bytes = n
    }
    private func clear() {
        clearing = true
        Task {
            URLCache.shared.removeAllCachedResponses()
            if let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first, let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for u in items { try? FileManager.default.removeItem(at: u) }
            }
            await load(); clearing = false
        }
    }
}

/// Taille du cache client (URLCache + dossier Caches), hors thread principal.
nonisolated func msClientCacheBytes() -> Int {
    var total = URLCache.shared.currentDiskUsage
    guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
          let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] else { return total }
    for u in files { total += (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
    return total
}

/// « Diagnostics » : processus du serveur (mêmes données que la fenêtre Diagnostics du Mac).
struct MobileDiagnosticsPage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var tree: DiagProcessTree?
    @State private var loading = false
    var body: some View {
        MSPage(spacing: 21) {
            if let t = tree {
                MSSection("Server") {
                    MSRowLayout(label: "Server PID", detail: String(t.serverPid))
                    MSSeparator()
                    MSRowLayout(label: "Process count", detail: "\(t.processes.count)")
                }
                MSSection("Processes") {
                    ForEach(Array(t.processes.enumerated()), id: \.element.pid) { i, p in
                        VStack(alignment: .leading, spacing: 0) {
                            if i > 0 { MSSeparator() }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.command).font(.system(size: 14, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                Text(verbatim: "PID \(p.pid) · \(String(format: "%.1f", p.cpu))% CPU · \(p.rssKb / 1024) MB").font(MSType.caption).foregroundStyle(T3M.muted)
                            }
                            .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, MSMetrics.hig.vPad)
                        }
                    }
                }
            } else {
                MSNote(loading ? "Checking…" : "Connect an environment to see its processes.")
            }
        }
        .msPageChrome("Diagnostics")
        .refreshable { await load() }
        .task { await load() }
    }
    private func load() async {
        loading = true
        tree = await store.diagnosticsProcesses()
        loading = false
    }
}

/// « Open source licenses » : composants tiers de l'app iOS.
struct MSLicenseEntry: Identifiable, Hashable {
    let name: String, version: String?, license: String, sourceURL: URL?, notice: String
    var id: String { name }
}

/// Liste T3 (SettingsOpenSourceLicensesRouteScreen.tsx) : lignes séparées, recherche en bas.
/// L'app iOS n'embarque aucun paquet tiers (FondationKit seul, sans dépendance) : liste vide.
struct MobileLicensesPage: View {
    static let entries: [MSLicenseEntry] = []
    @State private var query = ""
    private var filtered: [MSLicenseEntry] {
        Self.entries.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.license.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if Self.entries.isEmpty {
                    Text("This build ships no third-party packages.").font(MSType.body).foregroundStyle(T3M.muted)
                        .multilineTextAlignment(.center).padding(.horizontal, 24).padding(.vertical, 48)
                } else if filtered.isEmpty {
                    Text("No licenses match that search.").font(MSType.body).foregroundStyle(T3M.muted)
                        .multilineTextAlignment(.center).padding(.horizontal, 24).padding(.vertical, 48)
                }
                ForEach(filtered) { e in
                    NavigationLink { MobileLicenseNotice(entry: e) } label: {
                        MSRowLayout(label: e.name, description: [e.version, e.license].compactMap { $0 }.joined(separator: " · ")) {
                            Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.muted)
                        }
                    }.buttonStyle(.plain)
                    Divider()
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(T3M.muted)
                TextField("Search packages", text: $query).accessibilityLabel("Search open-source licenses")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(T3M.muted) }
                        .accessibilityLabel("Clear package search")
                }
            }
            .padding(.horizontal, 16).frame(height: 48)
            .mobileGlassCapsule()
            .padding(.horizontal, 20).padding(.bottom, 8)
        }
        .msPageChrome("Open source licenses")
    }
}

struct MobileLicenseNotice: View {
    let entry: MSLicenseEntry
    var body: some View {
        MSPage(spacing: 17.5) {
            VStack(alignment: .leading, spacing: 8) {
                Text(entry.name).font(.system(size: 24, weight: .bold))
                Text([entry.version, entry.license].compactMap { $0 }.joined(separator: " · ")).font(MSType.body).foregroundStyle(T3M.muted)
                if let url = entry.sourceURL {
                    Link(destination: url) {
                        HStack(spacing: 8) {
                            Text("Project source").font(.system(size: 16, weight: .medium))
                            Image(systemName: "arrow.up.right").font(.system(size: 16, weight: .semibold))
                        }.frame(minHeight: 48)
                    }.accessibilityHint("Opens the project website")
                }
            }.padding(.horizontal, 4).frame(maxWidth: .infinity, alignment: .leading)
            Text(entry.notice).font(.system(size: 16, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                .msCard()
        }
        .msPageChrome("License notice")
    }
}

/// T3 SettingsRow fullScreenTarget="SettingsLegal" : le document s'ouvre en modale (modalRoute).
struct MSLegalRow: View {
    @Bindable var store: FondationStoreViewModel
    @State private var open = false
    @Environment(\.openURL) private var openURL
    var body: some View {
        Button { open = true } label: {
            MSRowLayout(icon: "doc.text", label: "Legal") { MSChevron() }.contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Legal")
        .accessibilityAddTraits(.isButton)
        .fullScreenCover(isPresented: $open) {
            NavigationStack {
                MobileLegalPage()
                    .toolbar {
                        // T3 SheetHeader : « Close legal document » et action safari « Open legal documents in
                        // external browser ». Le document est servi par l'environnement (GET /legal de fondationd).
                        ToolbarItem(placement: .topBarLeading) {
                            Button { open = false } label: { Image(systemName: "xmark") }
                                .accessibilityLabel("Close legal document")
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { openURL(store.baseURL.appendingPathComponent("legal")) } label: { Image(systemName: "safari") }
                                .accessibilityLabel("Open legal documents in external browser")
                        }
                    }
            }
        }
    }
}

/// « Legal » : document plein écran (texte local natif).
struct MobileLegalPage: View {
    var body: some View {
        // Même politique que le Mac (FondationKit PrivacyPolicy.swift).
        MSPage(spacing: 14) {
            Text(PrivacyPolicy.summary).font(MSType.body).foregroundStyle(T3M.fg)
            ForEach(PrivacyPolicy.sections) { section in
                VStack(alignment: .leading, spacing: 6) {
                    Text(section.title).font(MSType.body.weight(.semibold)).foregroundStyle(T3M.fg)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(Array(section.paragraphs.enumerated()), id: \.offset) { _, p in
                        Text(p).font(MSType.body).foregroundStyle(T3M.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("Updated \(PrivacyPolicy.updated)").font(MSType.body).foregroundStyle(T3M.muted)
        }
        .msPageChrome("Legal")
    }
}

// MARK: - Archive : MobileArchivedThreadsScreen (MobileMiscArchive.swift)

/// [ios-parity2] T3 scheduledTaskPresentation formatNextScheduledTaskRun : prochaine exécution d'une tâche.
enum MSTaskNextRun {
    /// Heure fixe (jours de la semaine, 0 = dimanche), une seule fois, ou intervalle depuis le dernier lancement.
    static func next(_ t: ScheduledTask, _ o: MSTaskOptions?, now: Date = Date()) -> Date? {
        let cal = Calendar.current
        switch o?.mode ?? (t.intervalSecs > 0 ? "interval" : "") {
        case "fixed_time":
            guard let o else { return nil }
            let hm = o.timeOfDay.split(separator: ":").compactMap { Int($0) }
            guard hm.count >= 2 else { return nil }
            for offset in 0...7 {
                guard let day = cal.date(byAdding: .day, value: offset, to: now),
                      let at = cal.date(bySettingHour: hm[0], minute: hm[1], second: 0, of: day) else { continue }
                let weekday = cal.component(.weekday, from: at) - 1
                if at > now && (o.weekdays.isEmpty || o.weekdays.contains(weekday)) { return at }
            }
            return nil
        case "once":
            guard let ms = o?.runAtMs, t.lastRunAtMs == nil else { return nil }
            return Date(timeIntervalSince1970: Double(ms) / 1000)
        case "interval":
            guard t.intervalSecs > 0 else { return nil }
            let last = t.lastRunAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? now
            return last.addingTimeInterval(Double(t.intervalSecs))
        default:
            return nil
        }
    }

    static func format(_ next: Date, now: Date = Date()) -> String {
        let remaining = next.timeIntervalSince(now)
        if remaining <= 0 { return "Next run due" }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: next)).day ?? 0
        if days == 0 {
            if remaining < 60 { return "Next run in less than a minute" }
            let minutes = Int((remaining / 60).rounded())
            if minutes < 60 { return minutes == 1 ? "Next run in 1 minute" : "Next run in \(minutes) minutes" }
            let hours = Int((remaining / 3600).rounded())
            return hours == 1 ? "Next run in 1 hour" : "Next run in \(hours) hours"
        }
        let time = next.formatted(date: .omitted, time: .shortened)
        if days == 1 { return "Next run tomorrow at \(time)" }
        if days <= 7 { return "Next run next \(next.formatted(.dateTime.weekday(.wide))) at \(time)" }
        let sameYear = cal.component(.year, from: next) == cal.component(.year, from: now)
        let date = sameYear ? next.formatted(.dateTime.month(.abbreviated).day()) : next.formatted(.dateTime.month(.abbreviated).day().year())
        return "Next run \(date) at \(time)"
    }
}


/// Réglages > Threads > « Text generation » (T3 `textGenerationModelSelection`) : modèle qui écrit les
/// titres des fils après le premier message et pour « Regenerate title ». Le démon le lit dans son KV
/// (`text_generation_model`, crates/fondation-remote/src/thread_titles.rs).
struct MobileTitleGenerationSection: View {
    let store: FondationStoreViewModel
    @State private var setting = TitleGenerationSetting()
    @State private var loaded = false

    private var options: [(String, String, String?)] {
        var out: [(String, String, String?)] = [
            ("", "Same as the thread", "The thread's provider, with a small model."),
            ("off", "Off", "Titles come from the first message."),
        ]
        for p in store.providers where ["claude", "codex"].contains(p.driverKind) {
            for m in p.models { out.append(("\(p.instanceId)/\(m.id)", m.label, p.label)) }
            if p.models.isEmpty { out.append((p.instanceId, p.label, nil)) }
        }
        return out
    }

    var body: some View {
        MSSection("Text generation", footer: "Writes thread titles with your signed-in provider. A title you rename stays.") {
            MSMenuRow(icon: "textformat.abc", label: "Text generation model", options: options, selection: Binding(
                get: { setting.selection },
                set: { v in
                    setting.setSelection(v)
                    let s = setting
                    Task { await store.saveTitleGenerationSetting(s) }
                }
            ))
            .disabled(!loaded)
        }
        .task {
            setting = await store.loadTitleGenerationSetting()
            loaded = true
        }
    }
}
