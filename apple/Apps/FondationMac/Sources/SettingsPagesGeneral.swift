import AVFoundation
import AppKit
import FondationKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

@MainActor
extension FondationStoreViewModel {
    /// Liaison vers un champ de `ServerSettings` : écrit immédiatement via `PUT /api/settings`.
    func serverBinding<T>(_ kp: WritableKeyPath<ServerSettings, T>, fallback: T) -> Binding<T> {
        // MacSettingsSync.swift : cache, changement accepté avant chargement, 3 essais, rejeu.
        Binding(
            get: { MacServerSettings.value(self, kp, fallback: fallback) },
            set: { v in MacServerSettings.set(self, kp, v) }
        )
    }
}

// ── General ──

struct GeneralSettingsPage: View {
    @AppStorage(Pref.navPRs) private var navPRs = true
    @AppStorage(Pref.navIssues) private var navIssues = true
    /// Le regroupement par projet de Fondation est le mode "Boring sidebar" de Labs (même clé).
    @AppStorage(Pref.boringSidebar) private var projectGrouping = false
    @AppStorage(Pref.projectOrder) private var projectOrder = "updated_at"
    @AppStorage(Pref.workingSection) private var workingSection = true
    @AppStorage(Pref.confirmUnpin) private var confirmUnpin = false
    @AppStorage(Pref.confirmArchive) private var confirmArchive = false
    @AppStorage(Pref.confirmDelete) private var confirmDelete = true
    @AppStorage(Pref.confirmTerminalClose) private var confirmTerminalClose = SharedPrefs.confirmTerminalCloseDefault
    @AppStorage(QuitShortcutPref.key) private var confirmQuit = QuitShortcutPref.defaultValue
    @AppStorage(Pref.language) private var language = "system"
    @AppStorage(Pref.timeFormat) private var timeFormat = "locale"

    var body: some View {
        // Notifications moved to their own page (Settings > Notifications, SettingsNotifications.swift).
        // [ui-mode] Simple: Language and one "Ask before deleting or archiving" switch. The rest is advanced.
        SSection("Sidebar") {
            SRow("Navigation entries", "Choose which links appear in the sidebar. Settings always stays visible, and Usage lives on the account bar ring. Saved on this device.") {
                Menu {
                    Toggle("Pull requests", isOn: $navPRs)
                    Toggle("Issues", isOn: $navIssues)
                    Divider()
                    Button("Show all") { navPRs = true; navIssues = true }
                } label: {
                    SDropdownLabel(text: "\([navPRs, navIssues].filter { $0 }.count) of 2 on")
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Navigation entries: \([navPRs, navIssues].filter { $0 }.count) of 2 on")
            }
            SRow("Project grouping", "Group sidebar threads into project folders. Pinned threads stay on top, and Snoozed and Settled stay below the folders. Same setting as Boring sidebar in Labs.") { SSwitch(isOn: $projectGrouping, label: "Project grouping") }
                .titleExtra { SResetIcon(projectGrouping != false, label: "Reset project grouping to default") { projectGrouping = false } }
            SRow("Project order", "Order of projects in the sidebar project picker and command palette.") {
                SPicker(value: $projectOrder, options: [("updated_at", "Last user message"), ("created_at", "Created at"), ("manual", "Manual")], label: "Project order")
            }
            SRow("Working section", "Fold working and monitoring threads into a Working section. They return to the top of the inbox when they need you. The boring sidebar in Labs has no Working section.") {
                SSwitch(isOn: $workingSection, label: "Working section")
            }
            .titleExtra { SResetIcon(workingSection != true, label: "Reset working section to default") { workingSection = true } }
        }
        .advancedOnly()
        SSection("Confirmations") {
            // D4: writes both preferences; on when either one is on.
            SRow("Ask before deleting or archiving", "Ask before a chat is deleted or archived.") {
                SSwitch(isOn: Binding(get: { confirmArchive || confirmDelete },
                                      set: { confirmArchive = $0; confirmDelete = $0 }),
                        label: "Ask before deleting or archiving")
            }
            .simpleOnly()
            Group {
                SRow("Unpin confirmation", "Ask before unpinning a thread from the pinned section.") { SSwitch(isOn: $confirmUnpin, label: "Confirm thread unpinning") }
                SRow("Archive confirmation", "Require a second click on the inline archive action before a thread is archived.") { SSwitch(isOn: $confirmArchive, label: "Confirm thread archiving") }
                SRow("Delete confirmation", "Ask before deleting a thread and its chat history.") { SSwitch(isOn: $confirmDelete, label: "Confirm thread deletion") }
                SRow("Terminal close confirmation", "Ask before closing terminals and stopping their running processes.") { SSwitch(isOn: $confirmTerminalClose, label: "Confirm terminal closing") }
                SRow("Quit shortcut", "Hold mode also quits on two quick presses.") { SPicker(value: $confirmQuit, options: QuitShortcutPref.options, width: 160, label: "Quit shortcut behavior") }
                    .titleExtra { SResetIcon(confirmQuit != QuitShortcutPref.defaultValue, label: "Reset quit shortcut behavior to default") { confirmQuit = QuitShortcutPref.defaultValue } }
            }
            .advancedOnly()
        }
        SSection("Display") {
            SRow("Language", "System default follows your browser or OS language.") {
                SPicker(value: $language, options: [("system", "System default"), ("en", "English"), ("fr", "Français")], label: "Language")
            }
            .onChange(of: language) { _, v in
                // Appliqué au prochain lancement de l'app.
                if v == "system" {
                    UserDefaults.standard.removeObject(forKey: "AppleLanguages")
                } else {
                    UserDefaults.standard.set([v], forKey: "AppleLanguages")
                }
            }
            SRow("Time format", "System default follows your browser or OS clock preference.") {
                SPicker(value: $timeFormat, options: [("locale", "System default"), ("12h", "12-hour"), ("24h", "24-hour")], label: "Timestamp format")
            }
            .unwiredSetting("Timestamps are formatted where they are drawn; no shared formatter reads the choice yet.")
        }
    }
}

// ── Appearance ──

/// Palettes d'accent intégrées : source unique `AccentPalette.all` (FondationKit), partagée avec iOS.
/// Les anciens identifiants enregistrés (t3code, t3chat, grove, ocean, ember, iris) restent valides
/// par `AccentPalette.aliases`.
struct ThemePreset: Identifiable, Hashable {
    let id: String
    let name: String
    /// Accent clair (export, duplication).
    let accent: UInt32
    let dark: UInt32

    static let all: [ThemePreset] = AccentPalette.all.map { .init(id: $0.id, name: $0.name, accent: $0.light, dark: $0.dark) }
}

struct CustomTheme: Codable, Hashable, Identifiable {
    var id: String { name }
    var name: String
    var accent: UInt32
    var appearance: String? = nil
    var background: UInt32? = nil
    var foreground: UInt32? = nil
    var border: UInt32? = nil
    /// Custom CSS de T3 : enregistré avec le thème et inclus à l'export (non appliqué aux vues natives).
    var customCSS: String? = nil
}

struct AppearanceSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @AppStorage(Pref.themeName) private var themeName = "t3code"
    @AppStorage(Pref.customThemes) private var customThemesJSON = ""
    @AppStorage(Pref.contrast) private var contrast = 100.0
    @AppStorage(Pref.glassOpacity) private var glassOpacity = 80.0
    @AppStorage(Pref.chatWidth) private var chatWidth = "comfortable"
    @AppStorage(Pref.htmlPreviewWidth) private var htmlPreviewWidth = "chat"
    // Same keys as the thread details card (ThreadDetailsLayout), so both lists agree.
    @AppStorage(ThreadDetailsLayout.itemsKey) private var threadDetailsItems = ""
    @AppStorage(ThreadDetailsLayout.orderKey) private var threadDetailsOrder = ""
    @AppStorage(Pref.effortDisplay) private var effortDisplay = "label"
    @AppStorage(Pref.renderMath) private var renderMath = true
    @AppStorage(Pref.uiFontFamily) private var uiFontFamily = ""
    @AppStorage(Pref.uiFontSize) private var uiFontSize = 16
    @AppStorage(Pref.monoFontFamily) private var monoFontFamily = ""
    @AppStorage(Pref.codeFontSize) private var codeFontSize = 13
    @AppStorage(Pref.wordWrap) private var wordWrap = SharedPrefs.wordWrapDefault
    @AppStorage(Pref.panelAnimationMs) private var panelAnimationMs = 0
    @AppStorage(Pref.envIdentification) private var envIdentification = "artwork"
    @AppStorage(Pref.composerContext) private var composerContext = false
    @AppStorage(Pref.separateFonts) private var separateFonts = false
    @AppStorage(Pref.fontSmoothing) private var fontSmoothing = true
    @AppStorage(Pref.promptFontFamily) private var promptFontFamily = ""
    @AppStorage(Pref.terminalFontFamily) private var terminalFontFamily = ""
    @AppStorage(Pref.promptFontSize) private var promptFontSize = 14
    @AppStorage(Pref.terminalFontSize) private var terminalFontSize = 12
    @State private var panelPreviewOpen = true

    @State private var creatingTheme = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "theme"
    @State private var editingTheme: CustomTheme?
    @State private var customizingRows = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "customize"
    @AppStorage(ThemeMix.lightKey) private var themeLight = ""
    @AppStorage(ThemeMix.darkKey) private var themeDark = ""
    @State private var importing = false
    @State private var removing = false
    @State private var removeSelection: Set<String> = []
    @State private var confirmRemove = false
    @State private var themeQuery = ""

    private var customThemes: [CustomTheme] { PrefJSON.decode(customThemesJSON, as: [CustomTheme].self) ?? [] }

    var body: some View {
        let theme = store.serverBinding(\.theme, fallback: "system")
        // [ui-mode] Simple: Theme, Color scheme, Text size. Palettes, interface and fonts are advanced.
        MacThemePicker(store: store)
        MacWorkingIndicatorPicker(store: store).advancedOnly()
        VStack(alignment: .leading, spacing: 12) {
            SText(text: "Color scheme", size: 15, weight: .semibold, lineHeight: 24)
                .foregroundStyle(SettingsColors.strong(scheme))
                .frame(height: 28, alignment: .top)
                .padding(.horizontal, 16)
            HStack(spacing: 11.5) {
                schemeCard("System", "system", theme, "Follow the system appearance")
                schemeCard("Light", "light", theme, "Use light mode")
                schemeCard("Dark", "dark", theme, "Use dark mode")
            }
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Appearance mode")
        }
        Group {
        HStack(spacing: 8) {
            SText(text: "Accent palettes", size: 15, weight: .semibold, lineHeight: 24).foregroundStyle(SettingsColors.strong(scheme))
            Spacer()
            SSmallButton("Create theme", icon: "paintbrush") { editingTheme = nil; creatingTheme = true }
                .keyboardShortcut("t", modifiers: [.command, .option, .shift])
            if customThemes.count + ThemePreset.all.count > 12 {
                STextField(placeholder: "Search themes...", text: $themeQuery, width: 160, height: 24)
                    .accessibilityLabel("Search themes...")
            }
            if removing {
                SSmallButton("Cancel") { removing = false; removeSelection = [] }
                    .accessibilityLabel("Cancel and clear the selection")
                SSmallButton("Remove selected", icon: "trash-2", destructive: true) { confirmRemove = true }
                    .disabled(removeSelection.isEmpty)
            } else {
                if !customThemes.isEmpty {
                    SSmallButton("Remove themes", icon: "trash-2") { removing = true }
                }
                SSmallButton("Add theme", icon: "plus") { importing = true }
            }
        }
        .frame(height: 24)
        .padding(.horizontal, 16)
        .padding(.top, 32)
        .padding(.bottom, 12)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
            ForEach(ThemePreset.all.filter { themeQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(themeQuery) }) { t in
                themeCard(id: t.id, name: t.name, accent: t.accent, dark: t.dark, removable: false)
            }
            ForEach(customThemes.filter { themeQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(themeQuery) }) { t in
                themeCard(id: "custom:\(t.name)", name: t.name, accent: t.accent, dark: t.accent, removable: true)
            }
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Colors & themes")
        .padding(.bottom, 32)
        .sheet(isPresented: $importing) {
            ThemeImportSheet(existing: customThemes, onImport: { t in
                addCustom(t)
                let id = "custom:\(t.name)"
                ThemeMix.use(id, light: true, dark: true)
                if UserDefaults.standard.string(forKey: Pref.themeName) != id {
                    ToastCenter.shared.show(.error, t.name, description: "Theme added, but it could not be selected. Try again.")
                }
            }, onClose: { importing = false })
        }
        .confirmationDialog("Remove themes", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove selected", role: .destructive) {
                for n in removeSelection { removeCustom(n) }
                removeSelection = []; removing = false
            }
        } message: { Text("You can bring it back anytime by importing its JSON file.") }
        .sheet(isPresented: $creatingTheme) {
            ThemeEditorSheet(editing: editingTheme, existingNames: customThemes.map(\.name) + ThemePreset.all.map(\.name), onSave: { t, old in
                if let old, old != t.name { customThemesJSON = PrefJSON.encode(customThemes.filter { $0.name != old }) }
                addCustom(t)
                themeName = "custom:\(t.name)"
            }, onClose: { creatingTheme = false })
        }
        }
        .advancedOnly()
        SSection("Text") {
            SRow("Text size", "Size of the text outside code blocks and the terminal.") {
                SIntPicker(value: $uiFontSize, options: (12...20).map { ($0, "\($0) px") }, width: 110, label: "Text size")
            }
            .titleExtra { SResetIcon(uiFontSize != 16, label: "Reset text size to default") { uiFontSize = 16 } }
        }
        .padding(.top, 24)
        .unwiredSetting("Text sizes are fixed per view; there is no app-wide font scale yet.")
        SSection("Interface") {
            SRow("Contrast", "Adjust the contrast of colors and borders across the interface.") {
                slider($contrast, 50...200, "Contrast")
            }
            .unwiredSetting("Theme colors do not take a contrast factor yet.")
            SRow("Glass opacity", "Higher values make menus, dialogs, and the composer more solid.") {
                slider($glassOpacity, 40...100, "Glass opacity")
            }
            .unwiredSetting("Menus, dialogs and the composer use fixed materials.")
            SRow("Chat width", "Set how wide messages and the composer can grow on large screens.") {
                SPicker(value: $chatWidth, options: [("compact", "Compact"), ("comfortable", "Comfortable"), ("wide", "Wide"), ("full", "Full width")], width: 160, label: "Chat width")
            }
            SRow("HTML preview width", "Let HTML previews in a chat grow wider than its messages, which stay centered.") {
                SPicker(value: $htmlPreviewWidth, options: [("chat", "Match chat (default)"), ("wide", "Wide"), ("full", "Full width")], width: 160, label: "HTML preview width")
            }
            .unwiredSetting("Chats have no inline HTML preview yet.")
            SRow("Thread details", "Choose what the thread details card shows. On the card, right-click for this list or drag an item to move it.") {
                let shown = ThreadDetailsItem.allCases.filter { ThreadDetailsLayout.isVisible($0, csv: threadDetailsItems) }.count
                Menu {
                    ThreadDetailsChooseMenu(itemsCSV: $threadDetailsItems, orderCSV: $threadDetailsOrder)
                } label: {
                    SDropdownLabel(text: "\(shown) of \(ThreadDetailsItem.allCases.count) on", width: 160)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Thread details: \(shown) of \(ThreadDetailsItem.allCases.count) on")
            }
            SRow("Sidebar thread rows", "Choose what sidebar thread cards show, and where.") {
                SButton("Customize") { customizingRows = true }
                    .sheet(isPresented: $customizingRows) {
                        SidebarRowLayoutSheet { customizingRows = false }
                    }
            }
            SRow("Effort display", "Show reasoning effort in the composer as its name, such as High, or as bars.") {
                SPicker(value: $effortDisplay, options: [("label", "Word (default)"), ("bars", "Bars")], width: 160, label: "Effort display")
            }
            .unwiredSetting("The model chip shows the effort as a word only; there is no bars style yet.")
            SRow("Render math", #"Typeset LaTeX math, such as $x^2$ or \[x^2\], in messages and Markdown previews. The composer keeps TeX source editable."#) {
                SSwitch(isOn: $renderMath, label: "Render math")
            }
            .titleExtra { SResetIcon(renderMath != true, label: "Reset math rendering to default") { renderMath = true } }
            .unwiredSetting("Messages do not typeset LaTeX yet.")
            SAdvanced {
                SRow("Panel animations", "Set how fast panels open and close.") {
                    HStack(spacing: 12) {
                        panelPreview
                        Text("\(panelAnimationMs) ms").font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(SettingsColors.strong(scheme))
                            .frame(width: 48, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6).fill(scheme == .dark ? Color.white.opacity(0.03) : Color.black.opacity(0.03)))
                        SSlider(value: Binding(get: { Double(panelAnimationMs) }, set: { panelAnimationMs = Int($0) }), range: 0...400, step: 25, label: "Panel animation duration")
                            .frame(width: 92)
                    }
                }
                .unwiredSetting("Panel animations use fixed durations.")
                SRow("Environment identification", "Show Dev or Nightly artwork in the sidebar header.") {
                    SPicker(value: $envIdentification, options: [("artwork", "Artwork"), ("nightly-artwork", "Nightly artwork"), ("dev-artwork", "Dev artwork"), ("pill", "Version pill"), ("none", "None")], width: 110, label: "Environment identification")
                }
                .unwiredSetting("The sidebar header has no Dev or Nightly artwork yet.")
                SRow("Composer context", "Keep branch and worktree controls below the composer after a thread starts.") {
                    SSwitch(isOn: $composerContext, label: "Keep composer context visible in active threads")
                }
                .titleExtra { resetIcon(composerContext != false, label: "Reset composer context to default") { composerContext = false } }
                .unwiredSetting("The composer does not read this choice yet.")
                SRow("Translucent sidebar", "Use macOS vibrancy behind the left sidebar.") {
                    SSwitch(isOn: store.serverBinding(\.translucentSidebar, fallback: true), label: "Translucent sidebar")
                }
            }
        }
        .advancedOnly()
        SSection("Typography") {
            SRow("Interface font", "Everything outside code blocks and the terminal.") {
                HStack(spacing: 8) {
                    fontMenu($uiFontFamily, placeholder: "System", mono: false)
                    SIntPicker(value: $uiFontSize, options: (12...20).map { ($0, "\($0) px") }, width: 110, label: "Interface font size")
                }
            }
            .titleExtra { SResetIcon(!uiFontFamily.isEmpty || uiFontSize != 16, label: "Reset interface font to default") { uiFontFamily = ""; uiFontSize = 16 } }
            .unwiredSetting("Views use the system font at fixed sizes; there is no app-wide font setting yet.")
            SBlock {
                PromptFontPreview(font: uiFontFamily.isEmpty ? .system(size: CGFloat(uiFontSize)) : .custom(uiFontFamily, size: CGFloat(uiFontSize)),
                                  monoSize: CGFloat(codeFontSize))
            }
            .unwiredSetting("Preview of the interface font above.")
            SRow(separateFonts ? "Code font" : "Monospace font", separateFonts ? "Code blocks, diffs, and file previews." : "Code blocks, diffs, file previews, and the terminal.") {
                HStack(spacing: 8) {
                    fontMenu($monoFontFamily, placeholder: "SF Mono", mono: true)
                    SIntPicker(value: $codeFontSize, options: (10...18).map { ($0, "\($0) px") }, width: 110, label: "Code font size")
                }
            }
            .titleExtra {
                SResetIcon(!monoFontFamily.isEmpty || codeFontSize != 13, label: separateFonts ? "Reset code font to default" : "Reset monospace font to default") {
                    monoFontFamily = ""; codeFontSize = 13
                }
            }
            .unwiredSetting("Code blocks, diffs and the terminal use SF Mono at fixed sizes.")
            SBlock {
                Text("$ cargo test --workspace\n   Compiling fondation-remote v0.1.0\n    Finished test [unoptimized] in 4.21s")
                    .font(monoFontFamily.isEmpty ? .system(size: CGFloat(codeFontSize), design: .monospaced) : .custom(monoFontFamily, size: CGFloat(codeFontSize)))
                    .foregroundStyle(T3.text(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(T3.codeBg(scheme))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .accessibilityLabel("Terminal input")
            }
            .unwiredSetting("Preview of the monospace font above.")
            Group {
            if separateFonts {
                SRow("Prompt font", "The composer and your messages.") {
                    HStack(spacing: 8) {
                        fontMenu($promptFontFamily, placeholder: "Same as monospace", mono: true, label: "Prompt font family")
                        SIntPicker(value: $promptFontSize, options: (10...20).map { ($0, "\($0) px") }, width: 110, label: "Prompt font size")
                    }
                }
                SRow("Terminal font", "The integrated terminal.") {
                    HStack(spacing: 8) {
                        fontMenu($terminalFontFamily, placeholder: "Same as monospace", mono: true, label: "Terminal font family")
                        SIntPicker(value: $terminalFontSize, options: (9...20).map { ($0, "\($0) px") }, width: 110, label: "Terminal font size")
                    }
                }
            }
            }
            .unwiredSetting("The composer and the terminal use fixed fonts.")
            SRow("Word wrap", "Wrap long lines in code blocks, diffs, and file previews by default.") {
                SSwitch(isOn: $wordWrap, label: "Wrap code, diffs, and file previews by default")
            }
            .titleExtra { resetIcon(wordWrap != SharedPrefs.wordWrapDefault, label: "Reset word wrapping to default") { wordWrap = SharedPrefs.wordWrapDefault } }
            SAdvanced {
                SRow("Separate fonts", "Set the prompt, code, and terminal fonts separately instead of one monospace font.") {
                    SSwitch(isOn: $separateFonts, label: "Separate fonts")
                }
                .unwiredSetting("The composer and the terminal use fixed fonts.")
                SRow("Font smoothing", "Use thinner grayscale text smoothing instead of the macOS default.") {
                    SSwitch(isOn: $fontSmoothing, label: "Font smoothing")
                }
            }
        }
        .advancedOnly()
    }

    private func schemeCard(_ title: String, _ value: String, _ b: Binding<String>, _ a11y: String) -> some View {
        let sel = b.wrappedValue == value
        return Button { b.wrappedValue = value } label: {
            VStack(spacing: 6) {
                Group {
                    if value == "system" {
                        ZStack {
                            SchemePreview(dark: false)
                            SchemePreview(dark: true).mask(HStack(spacing: 0) { Color.clear.frame(width: 126); Color.black })
                        }
                    } else {
                        SchemePreview(dark: value == "dark")
                    }
                }
                .frame(width: 255, height: 138)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(1)
                .sBorder(scheme == .dark ? Color.white.opacity(0.048) : Color.black.opacity(0.06), radius: 8)
                Text(title).font(SFont.ui(12, .medium))
                    .foregroundStyle(sel ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme))
                    .frame(height: 16)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .frame(height: 180, alignment: .top)
            .background(sel ? (scheme == .dark ? T3.hex(0x030303) : T3.hex(0xFCFCFC)) : SettingsColors.themeCard(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                if sel {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(SettingsColors.switchOn, lineWidth: 2).padding(1)
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(SettingsColors.themeCardBorder(scheme), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(a11y)
    }

    private func themeCard(id: String, name: String, accent: UInt32, dark: UInt32, removable: Bool) -> some View {
        // Les anciens identifiants (iris, t3code...) désignent la palette la plus proche.
        let lightId = AccentPalette.canonicalID(themeLight.isEmpty ? themeName : themeLight)
        let darkId = AccentPalette.canonicalID(themeDark.isEmpty ? themeName : themeDark)
        return AccentPaletteCard(name: name, light: accent, dark: dark, usedLight: lightId == id, usedDark: darkId == id,
                                 select: { ThemeMix.use(id, light: true, dark: true) }) {
            // T3 `themeHalves` : un thème pour le clair, un autre pour le sombre.
            Button("Use for light mode only") {
                ThemeMix.use(id, light: true, dark: false)
                ToastCenter.shared.show(.success, name, description: "It’s now your light theme.")
            }
            Button("Use for dark mode only") {
                ThemeMix.use(id, light: false, dark: true)
                ToastCenter.shared.show(.success, name, description: "It’s now your dark theme.")
            }
            Button("Use for both light and dark") {
                ThemeMix.use(id, light: true, dark: true)
                ToastCenter.shared.show(.success, name, description: "It’s now active.")
            }
            Divider()
            Button("Duplicate theme") { duplicate(name: name, accent: accent) }
            if removable, let ct = customThemes.first(where: { $0.name == name }) {
                Button("Edit") { editingTheme = ct; creatingTheme = true }
            }
            Button("Export theme file") { exportTheme(customThemes.first(where: { $0.name == name }) ?? CustomTheme(name: name, accent: accent)) }
            if removable {
                Divider()
                Button("Remove", role: .destructive) { removeCustom(name) }
            }
        }
        .overlay(alignment: .topLeading) {
            if removing && removable {
                Toggle("", isOn: Binding(get: { removeSelection.contains(name) },
                                         set: { on in if on { removeSelection.insert(name) } else { removeSelection.remove(name) } }))
                    .toggleStyle(.checkbox).labelsHidden().padding(12)
                    .accessibilityLabel("Select \(name)")
            }
        }
    }

    /// Icône ↺ de T3 à côté du titre quand la valeur diffère du défaut.
    @ViewBuilder
    private func resetIcon(_ changed: Bool, label: String, action: @escaping () -> Void) -> some View {
        if changed {
            Button(action: action) {
                LucideIcon(name: "rotate-ccw", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        }
    }

    /// Aperçu de panneau qui glisse à la durée choisie ; un clic rejoue l'animation.
    private var panelPreview: some View {
        Button {
            panelPreviewOpen = false
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(panelAnimationMs) / 1000 + 0.05) {
                withAnimation(.easeOut(duration: Double(panelAnimationMs) / 1000)) { panelPreviewOpen = true }
            }
        } label: {
            HStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 2).fill(SettingsColors.kbd(scheme)).frame(width: 10)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(0..<4, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 1).fill(SettingsColors.muted(scheme).opacity(0.35)).frame(width: CGFloat(40 - i * 6), height: 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if panelPreviewOpen {
                    RoundedRectangle(cornerRadius: 2).fill(SettingsColors.kbd(scheme)).frame(width: 14)
                        .transition(.move(edge: .trailing))
                }
            }
            .padding(4)
            .frame(width: 76, height: 32)
            .clipped()
            .sBorder(SettingsColors.fieldBorder(scheme), radius: 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Replay panel animation preview")
    }

    private func fontMenu(_ b: Binding<String>, placeholder: String, mono: Bool, label: String? = nil) -> some View {
        FontFamilyPicker(family: b, placeholder: placeholder, mono: mono,
                         label: label ?? (mono ? "Monospace font family" : "Interface font family"))
    }

    private func slider(_ b: Binding<Double>, _ range: ClosedRange<Double>, _ label: String) -> some View {
        HStack(spacing: 12) {
            Text("\(Int(b.wrappedValue))%").font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(SettingsColors.strong(scheme))
                .frame(width: 48, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(scheme == .dark ? Color.white.opacity(0.03) : Color.black.opacity(0.03)))
            SSlider(value: b, range: range, step: 5, label: label).frame(width: 148)
        }
    }

    private func addCustom(_ t: CustomTheme) {
        var list = customThemes.filter { $0.name != t.name }
        list.append(t)
        customThemesJSON = PrefJSON.encode(list)
    }

    /// « Export theme file » : JSON du thème (Custom CSS compris), via le panneau d'enregistrement.
    private func exportTheme(_ t: CustomTheme) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(t.name).json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(t).write(to: url)
    }

    private func removeCustom(_ name: String) {
        customThemesJSON = PrefJSON.encode(customThemes.filter { $0.name != name })
        if themeName == "custom:\(name)" { themeName = "t3code" }
        if themeLight == "custom:\(name)" { themeLight = "" }
        if themeDark == "custom:\(name)" { themeDark = "" }
    }

    private func duplicate(name: String, accent: UInt32) {
        var candidate = "\(name) copy"
        var n = 2
        while customThemes.contains(where: { $0.name == candidate }) {
            candidate = "\(name) copy \(n)"
            n += 1
        }
        addCustom(CustomTheme(name: candidate, accent: accent))
    }

    private func hexValue(_ c: Color) -> UInt32 {
        let ns = NSColor(c).usingColorSpace(.sRGB) ?? .systemIndigo
        return (UInt32(ns.redComponent * 255) << 16) | (UInt32(ns.greenComponent * 255) << 8) | UInt32(ns.blueComponent * 255)
    }

    /// Couleur d'accent courante, lisible par l'app.
    static func currentAccent() -> Color {
        T3.hex(AccentStore.shared.accent(ThemeMix.drawingDark ? .dark : .light))
    }
}

// ── Chat ──

struct ChatSettingsPage: View {
    @AppStorage(Pref.richTextComposer) private var richText = true
    @AppStorage(Pref.sendShortcut) private var sendShortcut = "enter"
    /// Même clé que le composer (ComposerTriggerPrefs.showSkillsInSlashMenu), lue par le menu /.
    @AppStorage("pref.chat.showSkillsInSlashMenu") private var showSkillsInSlash = true
    @AppStorage(Pref.followUpBehavior) private var followUp = "steer"
    @AppStorage(Pref.openSubagentsIn) private var openSubagents = "panel"
    @AppStorage(Pref.toolCallsInChat) private var toolCalls = "showAll"
    @AppStorage(Pref.screenReaderAnnouncements) private var srAnnouncements = "status"
    @AppStorage(Pref.screenReaderWindowTitle) private var srWindowTitle = false
    @AppStorage(Pref.modelPickerStyle) private var modelPicker = "full"
    @AppStorage(Pref.modelChipLabel) private var modelChipLabel = "full"
    @UIModeSetting private var uiMode

    var body: some View {
        // [ui-mode] Simple: "Send with" only (the Send shortcut row, renamed). The rest is advanced.
        SSection(uiMode == .advanced ? "Composer" : "Keyboard") {
            SRow("Rich text composer", "Show formatted Markdown as you type.") { SSwitch(isOn: $richText, label: "Rich text composer") }
                .unwiredSetting("The composer is plain text; there is no Markdown editor yet.")
            SRow(uiMode == .advanced ? "Send shortcut" : "Send with", "Choose when Enter sends a prompt or inserts a new line") {
                SPicker(value: $sendShortcut, options: [("enter", "Enter"), ("cmdEnter", "⌘ + Enter")], width: 160, label: uiMode == .advanced ? "Send shortcut" : "Send with")
            }
            Group {
            SRow("Model picker", "Full shows providers, models, and reasoning side by side. Minimal is one short list of your favorite and recent models.") {
                SPicker(value: $modelPicker, options: [("full", "Full (default)"), ("minimal", "Minimal")], width: 160, label: "Model picker")
            }
            .titleExtra { SResetIcon(modelPicker != "full", label: "Reset model picker to default") { modelPicker = "full" } }
            SRow("Model label in composer", "Choose what the model button shows. Icon only keeps the details in its tooltip.") {
                SPicker(value: $modelChipLabel, options: [("full", "Full (default)"), ("compact", "Compact"), ("icon", "Icon only")], width: 160, label: "Model label in composer")
            }
            .titleExtra { SResetIcon(modelChipLabel != "full", label: "Reset model label to default") { modelChipLabel = "full" } }
            SAdvanced {
                SRow("Show skills in slash menu", "Also include skills in the / command menu. Skills always appear when you type $.") { SSwitch(isOn: $showSkillsInSlash, label: "Show skills in slash menu") }
            }
            }
            .advancedOnly()
        }
        Group {
        SSection("Follow-ups") {
            // T3 : la touche d'inversion suit le raccourci d'envoi (⌘ + Enter envoie → ⌘ + Shift + Enter inverse).
            SRow("Follow-up behavior", sendShortcut == "cmdEnter"
                 ? "Queue follow-ups while the agent runs or steer the current run. Press \(SettingsCopy.cmd) + Shift + Enter to do the opposite for one message."
                 : "Queue follow-ups while the agent runs or steer the current run. Press \(SettingsCopy.cmd) + Enter to do the opposite for one message.") {
                SPicker(value: $followUp, options: [("steer", "Steer"), ("queue", "Queue")], width: 160, label: "Follow-up behavior")
            }
        }
        SSection("Subagents and side chats") {
            SRow("Open subagents and side chats in", "Where a click opens a subagent, a side chat, or a thread on a linked environment. ⌘-click or middle-click opens it in the main view instead.") {
                SPicker(value: $openSubagents, options: [("panel", "Side panel"), ("main", "Main view")], width: 160, label: "Open subagents and side chats in")
            }
        }
        .unwiredSetting("Subagents and side chats open where their link says; the choice is not read yet.")
        SSection("Activity") {
            SRow("Tool calls in chat", "Hide the commands, edits, and searches agents run. Hide successful keeps failures. Zen shows only final answers. Approvals, questions, and errors always show.") {
                SPicker(value: $toolCalls, options: [("showAll", "Show all"), ("hideSuccessful", "Hide successful"), ("zen", "Zen")], width: 160, label: "Tool calls in chat")
            }
            .titleExtra { SResetIcon(toolCalls != "showAll", label: "Reset tool calls in chat to default") { toolCalls = "showAll" } }
        }
        .unwiredSetting("The timeline shows every tool call; there is no filter yet.")
        SSection("Screen reader") {
            SRow("Screen reader announcements", "What a screen reader hears from the open thread: a turn starting, needing you, and ending. Status and messages adds what the agent writes before its last message. Everything adds each step.") {
                SPicker(value: $srAnnouncements, options: [("off", "Off"), ("status", "Status only"), ("statusAndMessages", "Status and messages"), ("everything", "Everything")], width: 192, label: "Screen reader announcements")
            }
            SRow("Screen reader window title", "Start the window title with the thread's status, like Needs approval, and its name, so screen readers read them first when you switch apps. Taskbars, shared screens, and time trackers see it too.") {
                SSwitch(isOn: $srWindowTitle, label: "Screen reader window title")
            }
            .titleExtra { SResetIcon(srWindowTitle != false, label: "Reset screen reader window title to default") { srWindowTitle = false } }
        }
        .unwiredSetting("No screen reader announcements or status window title exist yet.")
        }
        .advancedOnly()
    }
}

// ── Diffs & pull requests ──

struct DiffsSettingsPage: View {
    // Same defaults as the diff panel (SharedPrefs), so a fresh install shows what it does.
    @AppStorage(Pref.diffLayout) private var layout = SharedPrefs.diffLayoutDefault
    @AppStorage(Pref.diffHideWhitespace) private var hideWhitespace = SharedPrefs.diffHideWhitespaceDefault
    @AppStorage(Pref.diffFileState) private var fileState = SharedPrefs.diffFileStateDefault
    @AppStorage(Pref.diffColors) private var colors = "red-green"
    @AppStorage(Pref.openPanelsProactively) private var proactive = true
    @AppStorage(Pref.openPRsInApp) private var openInApp = true

    var body: some View {
        SSection("Diffs") {
            SRow("Diff layout", "Show diffs stacked or side by side. The toggle in the diff toolbar changes this too.") {
                SPicker(value: $layout, options: [("stacked", "Stacked"), ("split", "Side by side")], width: 160, label: "Diff layout")
            }
            .titleExtra { SResetIcon(layout != SharedPrefs.diffLayoutDefault, label: "Reset diff layout to default") { layout = SharedPrefs.diffLayoutDefault } }
            SRow("Hide whitespace changes", "Set whether the diff panel ignores whitespace-only edits by default.") {
                SSwitch(isOn: $hideWhitespace, label: "Hide whitespace changes by default")
            }
            SRow("Default diff file state", "Start with files expanded or collapsed when opening diffs or a pull request's Code tab.") {
                SPicker(value: $fileState, options: [("collapsed", "Collapsed"), ("expanded", "Expanded")], width: 160, label: "Default diff file state")
            }
            .titleExtra { SResetIcon(fileState != SharedPrefs.diffFileStateDefault, label: "Reset default diff file state to default") { fileState = SharedPrefs.diffFileStateDefault } }
            SRow("Diff colors", "Choose colors for additions and deletions, including change counts.") {
                SPicker(value: $colors, options: [("red-green", "Red & green"), ("blue-orange", "Blue & orange")], width: 160, label: "Diff colors",
                        dots: colors == "blue-orange" ? [T3.hex(0xF97316), T3.hex(0x3B82F6)] : [T3.hex(0xEF4444), T3.hex(0x22C55E)])
            }
            .unwiredSetting("Diffs use the fixed T3.added and T3.removed colors, which error text shares.")
        }
        SSection("Pull requests") {
            SRow("Open pull requests and changes panels proactively", "Open linked pull requests first. Otherwise, open Changes for edits to at least 3 files or 50 lines.") {
                SSwitch(isOn: $proactive, label: "Open pull requests and changes panels proactively")
            }
            SRow("Open pull requests in Fondation", "Clicking a pull request link opens it in Fondation. Turn off to open pull request links like any other link, on your git host.") {
                SSwitch(isOn: $openInApp, label: "Open pull requests in Fondation")
            }
        }
        .unwiredSetting("Panels never open on their own, and pull request links follow Open links in.")
    }
}

// ── Voice ──

@MainActor
final class MicTester: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var state = "idle" // idle | recording | playing
    @Published var secondsLeft = 0
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-mic-test.m4a")

    static var hasUsageDescription: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
    }

    func start() {
        guard Self.hasUsageDescription else { state = "unavailable"; return }
        // Bloc appelé sur une file quelconque : `@Sendable` pour qu'il n'hérite pas du main actor (sinon plantage Swift 6).
        AVCaptureDevice.requestAccess(for: .audio) { @Sendable granted in
            Task { @MainActor in
                if granted { self.record() } else { self.state = "denied" }
            }
        }
    }

    private func record() {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1]
        recorder = try? AVAudioRecorder(url: url, settings: settings)
        guard recorder?.record(forDuration: 10) == true else { state = "idle"; return }
        state = "recording"
        secondsLeft = 10
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in
                self.secondsLeft -= 1
                if self.secondsLeft <= 0 { self.stopAndPlay() }
            }
        }
    }

    func stopAndPlay() {
        timer?.invalidate()
        recorder?.stop()
        player = try? AVAudioPlayer(contentsOf: url)
        player?.delegate = self
        if player?.play() == true { state = "playing" } else { state = "idle" }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.state = "idle"
            try? FileManager.default.removeItem(at: self.url)
        }
    }
}

struct VoiceSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.micOrder) private var micOrderJSON = ""
    @AppStorage(Pref.dictationMode) private var dictationMode = "auto"
    @AppStorage(Pref.transcriber) private var transcriber = "unset"
    @AppStorage(Pref.silenceFiltering) private var silenceFiltering = true
    @AppStorage(Pref.removeFillers) private var removeFillers = false
    @AppStorage(Pref.voiceDictionary) private var dictionaryJSON = ""
    @AppStorage(Pref.cleanupTranscripts) private var cleanup = false
    @AppStorage(Pref.readAloud) private var readAloud = "off"
    @StateObject private var tester = MicTester()
    @State private var mics: [(id: String, name: String)] = []
    @State private var sharedDictionaryJSON = ""
    @State private var sharedLoaded = false
    @State private var firstMic: String?
    @State private var voiceStatus: EnvironmentVoiceStatus?
    @AppStorage(DictationPrefs.cloudProvider) private var cloudProvider = CloudSpeechProvider.openai.rawValue
    @UIModeSetting private var uiMode

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        // [ui-mode] Simple: Dictation shortcut and Read aloud. Microphones, transcription, dictionary, cleanup are advanced.
        SSection(uiMode == .advanced ? "Input" : "Dictation") {
            Group {
                VoiceMicrophoneList { firstMic = $0 }
                    .unwiredSetting("Dictation records from the system input; the order is not read yet.")
                VoiceMicTestRow(deviceId: firstMic)
            }
            .advancedOnly()
            SRow("Dictation shortcut", "Tap to toggle, hold to talk.") {
                SPicker(value: $dictationMode, options: [("auto", "Auto"), ("hold", "Hold"), ("toggle", "Toggle")], width: 160, label: "Dictation shortcut mode", details: ["auto": "Tap to toggle, hold to talk", "hold": "Record while held", "toggle": "Tap to start, tap to stop"])
            }
        }
        Group {
        SSection("Transcription") {
            SRow("Transcribe with", transcribeDetail) {
                SPicker(value: $transcriber, options: [("unset", "Not set"), ("apple", voiceStatus?.apple.available == false ? "Apple Speech (unavailable)" : "Apple on this Mac"), ("whisper", "Local model (Whisper)"), ("cloud", "Cloud provider")], width: 200, label: "Transcribe with", icon: transcriber == "unset" ? "mic-off" : "mic",
                        details: ["apple": "On device, live text, works offline", "whisper": "Most accurate, on this Mac", "cloud": "Your API key, falls back on device"])
            }
            if transcriber != "unset" { VoiceLanguageRow() }
            if transcriber == "whisper" { VoiceLocalModelRows(store: store) }
            if transcriber == "cloud" { VoiceCloudRows(store: store) }
            if transcriber != "unset" { TranscriptionTestRow(store: store) }
            SRow("Silence filtering", silenceDetail) {
                SSwitch(isOn: $silenceFiltering, label: "Silence filtering").disabled(silenceHandled)
            }
            .unwiredSetting("Transcription does not read this switch yet.")
            SRow("Remove filler words", "Drop “um” and “uh” from transcripts.") { SSwitch(isOn: $removeFillers, label: "Remove filler words") }
        }
        SSection("Dictionary") {
            SStackRow("Your dictionary", "Names and terms to spell your way, saved on this device.") {
                SStringList(json: $dictionaryJSON, placeholder: "Add words, separated by commas", fieldLabel: "Add a word or phrase to the dictionary")
            }
            SStackRow("Shared dictionary", "Used by everyone who dictates on this environment.") {
                SStringList(json: $sharedDictionaryJSON, placeholder: "Add words, separated by commas", fieldLabel: "Add a word or phrase to the shared dictionary")
            }
            if !scopeProject.isEmpty { ProjectDictionaryRow(store: store, projectId: scopeProject) }
        }
        .task { await loadShared() }
        .onChange(of: sharedDictionaryJSON) { _, v in
            guard sharedLoaded else { return }
            MacKV.write(store, "voice.sharedDictionary", Data((v.isEmpty ? "[]" : v).utf8))
            UserDefaults.standard.set(v, forKey: VoiceW3.sharedMirrorKey)
        }
        SSection("Cleanup") {
            SRow("Clean up transcripts", "Off by default. Sends the transcript and nearby draft text, never audio, to the cleanup model.") {
                SSwitch(isOn: $cleanup, label: "Clean up transcripts")
            }
            if cleanup {
                VoiceCleanupInstructionsRow()
                VoiceCleanupExtraRows(store: store)
            }
        }
        .unwiredSetting("Dictation does not run a cleanup pass yet.")
        }
        .advancedOnly()
        SSection("Read aloud") {
            SRow("Speech provider", "Read completed replies with the play button beside Copy. Hosted providers receive the response text through the selected environment; a local model runs on it.") {
                SPicker(value: $readAloud, options: [("off", "Off"), ("system", "System voices"), ("openai", "OpenAI")], width: 160, label: "Read-aloud provider")
            }
            Group {
                if readAloud == "system" { ReadAloudSystemRows() }
                if readAloud == "openai" { ReadAloudHostedRows() }
            }
            .advancedOnly()
        }
        .onAppear { refreshMics() }
        .task(id: transcriber) { voiceStatus = await EnvironmentSpeechClient(baseURL: store.baseURL).status(timeout: 5) }
    }

    private func micRow(_ i: Int, _ m: (id: String, name: String)) -> some View {
        HStack(spacing: 8) {
            Text("\(i + 1)").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 16, height: 16)
            HStack(spacing: 7) {
                Text(m.name).font(SFont.ui(14)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
                if i == 0 {
                    Text("In use").font(SFont.ui(11)).foregroundStyle(T3.hex(0x00D492))
                        .padding(.horizontal, 4).frame(height: 16)
                        .background(RoundedRectangle(cornerRadius: 4).fill(T3.hex(0x00BC7D, 0.12)))
                }
            }
            Spacer(minLength: 8)
            LucideIcon(name: "grip-vertical", size: 14).foregroundStyle(SettingsColors.muted(scheme).opacity(0.7)).padding(.trailing, 13)
            SIconButton(icon: "arrow-up", label: "Move \(m.name) up") { move(m.id, -1) }.disabled(i == 0)
            SIconButton(icon: "arrow-down", label: "Move \(m.name) down") { move(m.id, 1) }.disabled(i == orderedMics.count - 1)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
    }

    private var transcribeDetail: String {
        if !store.isConnected { return "Connect an environment first." }
        if transcriber == "whisper", voiceStatus?.helper == false {
            let label = store.shell?.environment.name ?? "This Mac"
            return "\(label) can’t transcribe audio locally. Choose another destination."
        }
        return "Where your speech is turned into text."
    }

    /// Le fournisseur filtre déjà le silence : OpenAI en cloud, Apple Speech sur le Mac.
    private var silenceHandled: Bool { transcriber == "apple" || (transcriber == "cloud" && cloudProvider == CloudSpeechProvider.openai.rawValue) }
    private var silenceDetail: String {
        if transcriber == "apple" { return "Apple Speech handles silence itself." }
        if silenceHandled { return "OpenAI handles silence itself." }
        return "Skip silence and background noise before transcribing."
    }

    private var micTestDetail: String {
        switch tester.state {
        case "unavailable": return "Microphone access is not declared in this build (NSMicrophoneUsageDescription)."
        case "denied": return "Microphone access was denied. Allow it in System Settings > Privacy & Security."
        case "playing": return "Playing back your recording."
        default: return "Record ten seconds and play it back. The audio stays on this device."
        }
    }

    private var orderedMics: [(id: String, name: String)] {
        let order = PrefJSON.decode(micOrderJSON, as: [String].self) ?? []
        let all = [(id: "system", name: "System default")] + mics
        return all.sorted { a, b in
            (order.firstIndex(of: a.id) ?? Int.max) < (order.firstIndex(of: b.id) ?? Int.max)
        }
    }

    private func refreshMics() {
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        mics = session.devices.map { (id: $0.uniqueID, name: $0.localizedName) }
    }

    private func move(_ id: String, _ delta: Int) {
        var ids = orderedMics.map(\.id)
        guard let i = ids.firstIndex(of: id) else { return }
        let j = i + delta
        guard j >= 0, j < ids.count else { return }
        ids.swapAt(i, j)
        micOrderJSON = PrefJSON.encode(ids)
    }

    private func loadShared() async {
        switch await MacKV.read(store, "voice.sharedDictionary") {
        case .value(let d): if let s = String(data: d, encoding: .utf8) { sharedDictionaryJSON = s }
        case .absent, .failed: break
        }
        UserDefaults.standard.set(sharedDictionaryJSON, forKey: VoiceW3.sharedMirrorKey)
        sharedLoaded = true
    }
}

// ── SnapShots ──

// SnapshotsSettingsPage : SettingsSnapShots.swift (capture native, assistant, raccourci global).


/// Aperçu miniature d'un mode (carte "Color scheme" de T3), cotes relevées sur le DOM.
struct SchemePreview: View {
    let dark: Bool
    private func c(_ l: UInt32, _ d: UInt32) -> Color { T3.hex(dark ? d : l) }
    private var line: Color { Color(red: 0.5, green: 0.5, blue: 0.5).opacity(0.25) }
    private func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ fill: Color, border: Bool = false, opacity: Double = 1) -> some View {
        RoundedRectangle(cornerRadius: r, style: .continuous).fill(fill)
            .overlay { if border { RoundedRectangle(cornerRadius: r, style: .continuous).strokeBorder(line, lineWidth: 1) } }
            .frame(width: w, height: h).opacity(opacity).offset(x: x, y: y)
    }
    var body: some View {
        ZStack(alignment: .topLeading) {
            c(0xFCFCFC, 0x0A0A0A)
            c(0xFAFAFA, 0x0F0F10).frame(width: 56).overlay(alignment: .trailing) { line.frame(width: 1) }
            box(7, 11, 41, 11, 6, c(0xFFFFFF, 0x121212), border: true)
            box(7, 30, 41, 10, 6, c(0xF4F4F5, 0x27272A))
            box(7, 44, 41, 10, 6, c(0xE4E4E7, 0x27272A), opacity: 0.7)
            box(7, 57, 41, 10, 6, c(0xE4E4E7, 0x27272A), opacity: 0.5)
            box(122, 15, 61, 12, 8, c(0xE4E4E7, 0x27272A))
            box(68, 38, 87, 7, 4, line)
            box(68, 52, 66, 7, 4, line)
            box(66, 106, 173, 21, 6, c(0xFFFFFF, 0x121212), border: true)
            box(70, 114, 56, 5, 2.5, line, opacity: 0.7)
            Circle().fill(T3.hex(AccentStore.shared.accent(dark ? .dark : .light))).frame(width: 12, height: 12).offset(x: 223, y: 110)
            box(191, 11, 51, 63, 8, c(0xFFFFFF, 0x121212), border: true)
                .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
            ForEach(Array([0x22C55E, 0x8B5CF6, 0xEAB308].enumerated()), id: \.offset) { i, col in
                Circle().fill(T3.hex(UInt32(col))).frame(width: 3, height: 3).offset(x: 198, y: 22 + CGFloat(i) * 19)
                box(204, 22 + CGFloat(i) * 19, 22, 3, 1.5, line)
            }
        }
        .frame(width: 255, height: 138, alignment: .topLeading)
    }
}

