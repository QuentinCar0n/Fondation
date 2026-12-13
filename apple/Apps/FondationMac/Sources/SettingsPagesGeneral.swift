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
        Binding(
            get: { self.settings?[keyPath: kp] ?? fallback },
            set: { v in
                guard var s = self.settings else { return }
                s[keyPath: kp] = v
                self.settings = s
                Task { await self.saveSettings(s) }
            }
        )
    }
}

// ── General ──

struct GeneralSettingsPage: View {
    @AppStorage(Pref.threadNotifications) private var threadNotifications = "off"
    @AppStorage(Pref.inAppNotifications) private var inAppNotifications = true
    @AppStorage(Pref.navPRs) private var navPRs = true
    @AppStorage(Pref.navIssues) private var navIssues = true
    @AppStorage(Pref.navUsage) private var navUsage = true
    /// Le regroupement par projet de Fondation est le mode "Boring sidebar" de Labs (même clé).
    @AppStorage(Pref.boringSidebar) private var projectGrouping = false
    @AppStorage(Pref.projectOrder) private var projectOrder = "updated_at"
    @AppStorage(Pref.workingSection) private var workingSection = true
    @AppStorage(Pref.confirmUnpin) private var confirmUnpin = false
    @AppStorage(Pref.confirmArchive) private var confirmArchive = false
    @AppStorage(Pref.confirmDelete) private var confirmDelete = true
    @AppStorage(Pref.confirmTerminalClose) private var confirmTerminalClose = true
    @AppStorage(QuitShortcutPref.key) private var confirmQuit = QuitShortcutPref.defaultValue
    @AppStorage(Pref.language) private var language = "system"
    @AppStorage(Pref.timeFormat) private var timeFormat = "locale"

    var body: some View {
        SSection("Notifications") {
            SRow("Thread notifications", "System alerts when a thread finishes, fails, or needs input or approval. Applies to this device while Fondation is open.") {
                SPicker(value: $threadNotifications, options: [("off", "Off"), ("notifications", "Notifications only"), ("sound", "Sound only"), ("notifications-and-sound", "Notifications with sound")], width: 224, label: "Thread notifications")
            }
            .onChange(of: threadNotifications) { _, v in
                if ThreadNotifier.showsBanner(v) { requestNotificationPermission() }
            }
            SRow("In-app notifications", "Show a toast when another thread finishes, fails, or needs input or approval while this app has focus.") {
                SSwitch(isOn: $inAppNotifications, label: "In-app notifications")
            }
        }
        SSection("Sidebar") {
            SRow("Navigation entries", "Choose which links appear in the sidebar. Settings always stays visible. Saved on this device.") {
                Menu {
                    Toggle("Pull requests", isOn: $navPRs)
                    Toggle("Issues", isOn: $navIssues)
                    Toggle("Usage", isOn: $navUsage)
                    Divider()
                    Button("Show all") { navPRs = true; navIssues = true; navUsage = true }
                } label: {
                    SDropdownLabel(text: "\([navPRs, navIssues, navUsage].filter { $0 }.count) of 3 on")
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Navigation entries: \([navPRs, navIssues, navUsage].filter { $0 }.count) of 3 on")
            }
            SRow("Project grouping", "Group sidebar threads into project folders. Pinned threads stay on top, and Snoozed and Settled stay below the folders. Same setting as Boring sidebar in Labs.") { SSwitch(isOn: $projectGrouping, label: "Project grouping") }
            SRow("Project order", "Order of projects in the sidebar project picker and command palette.") {
                SPicker(value: $projectOrder, options: [("updated_at", "Last user message"), ("created_at", "Created at"), ("manual", "Manual")], label: "Project order")
            }
            SRow("Working section", "Fold working and monitoring threads into a Working section. They return to the top of the inbox when they need you. The boring sidebar in Labs has no Working section.") {
                SSwitch(isOn: $workingSection, label: "Working section")
            }
        }
        SSection("Confirmations") {
            SRow("Unpin confirmation", "Ask before unpinning a thread from the pinned section.") { SSwitch(isOn: $confirmUnpin, label: "Confirm thread unpinning") }
            SRow("Archive confirmation", "Require a second click on the inline archive action before a thread is archived.") { SSwitch(isOn: $confirmArchive, label: "Confirm thread archiving") }
            SRow("Delete confirmation", "Ask before deleting a thread and its chat history.") { SSwitch(isOn: $confirmDelete, label: "Confirm thread deletion") }
            SRow("Terminal close confirmation", "Ask before closing terminals and stopping their running processes.") { SSwitch(isOn: $confirmTerminalClose, label: "Confirm terminal closing") }
            SRow("Quit shortcut", "Hold mode also quits on two quick presses.") { SPicker(value: $confirmQuit, options: QuitShortcutPref.options, width: 160, label: "Quit shortcut behavior") }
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
        }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }
}

// ── Appearance ──

struct ThemePreset: Identifiable, Hashable {
    let id: String
    let name: String
    let accent: UInt32

    static let all: [ThemePreset] = [
        .init(id: "t3code", name: "Indigo", accent: 0x5D63E6),
        .init(id: "t3chat", name: "Orchid", accent: 0xC2477F),
        .init(id: "grove", name: "Grove", accent: 0x4F9D69),
        .init(id: "ocean", name: "Ocean", accent: 0x3B82C4),
        .init(id: "ember", name: "Ember", accent: 0xE0703A),
        .init(id: "iris", name: "Iris", accent: 0x8B5CF6),
    ]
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
    @AppStorage(Pref.threadDetails) private var threadDetails = AppearanceSettingsPage.defaultThreadDetails
    @AppStorage(Pref.sidebarRows) private var sidebarRows = AppearanceSettingsPage.defaultSidebarRows
    @AppStorage(Pref.effortDisplay) private var effortDisplay = "label"
    @AppStorage(Pref.renderMath) private var renderMath = true
    @AppStorage(Pref.uiFontFamily) private var uiFontFamily = ""
    @AppStorage(Pref.uiFontSize) private var uiFontSize = 16
    @AppStorage(Pref.monoFontFamily) private var monoFontFamily = ""
    @AppStorage(Pref.codeFontSize) private var codeFontSize = 13
    @AppStorage(Pref.wordWrap) private var wordWrap = true
    @AppStorage(Pref.panelAnimationMs) private var panelAnimationMs = 0
    @AppStorage(Pref.envIdentification) private var envIdentification = "artwork"
    @AppStorage(Pref.composerContext) private var composerContext = false
    @AppStorage(Pref.separateFonts) private var separateFonts = false
    @AppStorage(Pref.fontSmoothing) private var fontSmoothing = true
    @AppStorage(Pref.promptFontFamily) private var promptFontFamily = ""
    @AppStorage(Pref.terminalFontFamily) private var terminalFontFamily = ""
    @State private var panelPreviewOpen = true

    @State private var creatingTheme = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "theme"
    @State private var editingTheme: CustomTheme?
    @State private var customizingRows = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "customize"

    static let threadDetailItems: [(String, String)] = [
        ("status", "Status"), ("provider", "Provider"), ("model", "Model"), ("effort", "Effort"),
        ("branch", "Branch"), ("worktree", "Worktree"), ("pr", "Pull request"), ("diff", "Diff stats"),
        ("tokens", "Context usage"), ("cost", "Cost"), ("duration", "Duration"), ("created", "Created"),
        ("updated", "Updated"), ("project", "Project"),
    ]
    static let defaultThreadDetails = "status,provider,model,effort,branch,worktree,pr,diff,tokens,duration"
    static let sidebarRowItems: [(String, String)] = [
        ("project", "Project badge"), ("status", "Status"), ("branch", "Branch"), ("diff", "Diff stats"),
        ("pr", "Pull request"), ("time", "Relative time"), ("provider", "Provider icon"), ("unread", "Unread dot"),
    ]
    static let defaultSidebarRows = "project,status,diff,pr,time,unread"

    private var customThemes: [CustomTheme] { PrefJSON.decode(customThemesJSON, as: [CustomTheme].self) ?? [] }

    var body: some View {
        let theme = store.serverBinding(\.theme, fallback: "system")
        VStack(alignment: .leading, spacing: 12) {
            SText(text: "Color scheme", size: 16, weight: .semibold, lineHeight: 24)
                .foregroundStyle(SettingsColors.strong(scheme))
                .frame(height: 28, alignment: .top)
                .padding(.horizontal, 16)
            HStack(spacing: 11.5) {
                schemeCard("System", "system", theme, "Follow the system appearance")
                schemeCard("Light", "light", theme, "Use light mode")
                schemeCard("Dark", "dark", theme, "Use dark mode")
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Appearance mode")
        }
        HStack(spacing: 8) {
            SText(text: "Themes", size: 16, weight: .semibold, lineHeight: 24).foregroundStyle(SettingsColors.strong(scheme))
            Spacer()
            SSmallButton("Create theme", icon: "paintbrush") { editingTheme = nil; creatingTheme = true }
                .keyboardShortcut("t", modifiers: [.command, .option, .shift])
            SSmallButton("Add theme", icon: "plus") { importTheme() }
        }
        .frame(height: 24)
        .padding(.horizontal, 16)
        .padding(.top, 32)
        .padding(.bottom, 12)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
            ForEach(ThemePreset.all) { t in themeCard(id: t.id, name: t.name, accent: t.accent, theme: theme, removable: false) }
            ForEach(customThemes) { t in themeCard(id: "custom:\(t.name)", name: t.name, accent: t.accent, theme: theme, removable: true) }
        }
        .padding(.bottom, 32)
        .sheet(isPresented: $creatingTheme) {
            ThemeEditorSheet(editing: editingTheme, existingNames: customThemes.map(\.name) + ThemePreset.all.map(\.name), onSave: { t, old in
                if let old, old != t.name { customThemesJSON = PrefJSON.encode(customThemes.filter { $0.name != old }) }
                addCustom(t)
                themeName = "custom:\(t.name)"
            }, onClose: { creatingTheme = false })
        }
        SSection("Interface") {
            SRow("Contrast", "Adjust the contrast of colors and borders across the interface.") {
                slider($contrast, 50...200, "Contrast")
            }
            SRow("Glass opacity", "Higher values make menus, dialogs, and the composer more solid.") {
                slider($glassOpacity, 40...100, "Glass opacity")
            }
            SRow("Chat width", "Set how wide messages and the composer can grow on large screens.") {
                SPicker(value: $chatWidth, options: [("compact", "Compact"), ("comfortable", "Comfortable"), ("wide", "Wide"), ("full", "Full width")], width: 160, label: "Chat width")
            }
            SRow("HTML preview width", "Let HTML previews in a chat grow wider than its messages, which stay centered.") {
                SPicker(value: $htmlPreviewWidth, options: [("chat", "Match chat"), ("wide", "Wide"), ("full", "Full width")], width: 160, label: "HTML preview width")
            }
            SRow("Thread details", "Choose what the thread details card shows. On the card, right-click for this list or drag an item to move it.") {
                SToggleListButton(summaryWidth: 160, items: Self.threadDetailItems, csv: $threadDetails, title: "Thread details")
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
            SRow("Render math", "Typeset LaTeX math, such as $x^2$ or \\[x^2\\], in messages and Markdown previews. The composer keeps TeX source editable.") {
                SSwitch(isOn: $renderMath, label: "Render math")
            }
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
                SRow("Environment identification", "Show Dev or Nightly artwork in the sidebar header.") {
                    SPicker(value: $envIdentification, options: [("artwork", "Artwork"), ("nightly-artwork", "Nightly artwork"), ("dev-artwork", "Dev artwork"), ("pill", "Version pill"), ("none", "None")], width: 110, label: "Environment identification")
                }
                SRow("Composer context", "Keep branch and worktree controls below the composer after a thread starts.") {
                    SSwitch(isOn: $composerContext, label: "Keep composer context visible in active threads")
                }
                .titleExtra { resetIcon(composerContext != false, label: "Reset composer context to default") { composerContext = false } }
                SRow("Translucent sidebar", "Use macOS vibrancy behind the left sidebar.") {
                    SSwitch(isOn: store.serverBinding(\.translucentSidebar, fallback: true), label: "Translucent sidebar")
                }
            }
        }
        SSection("Typography") {
            SRow("Interface font", "Everything outside code blocks and the terminal.") {
                HStack(spacing: 8) {
                    fontMenu($uiFontFamily, placeholder: "System", mono: false)
                    SIntPicker(value: $uiFontSize, options: (12...20).map { ($0, "\($0) px") }, width: 110, label: "Interface font size")
                }
            }
            SBlock {
                PromptFontPreview(font: uiFontFamily.isEmpty ? .system(size: CGFloat(uiFontSize)) : .custom(uiFontFamily, size: CGFloat(uiFontSize)),
                                  monoSize: CGFloat(codeFontSize))
            }
            SRow("Monospace font", "Code blocks, diffs, file previews, and the terminal.") {
                HStack(spacing: 8) {
                    fontMenu($monoFontFamily, placeholder: "SF Mono", mono: true)
                    SIntPicker(value: $codeFontSize, options: (10...18).map { ($0, "\($0) px") }, width: 110, label: "Code font size")
                }
            }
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
            if separateFonts {
                SRow("Prompt font", "The composer and your messages.") {
                    fontMenu($promptFontFamily, placeholder: "Same as monospace", mono: true, label: "Prompt font family")
                }
                SRow("Terminal font", "The integrated terminal.") {
                    fontMenu($terminalFontFamily, placeholder: "Same as monospace", mono: true, label: "Terminal font family")
                }
            }
            SRow("Word wrap", "Wrap long lines in code blocks, diffs, and file previews by default.") {
                SSwitch(isOn: $wordWrap, label: "Wrap code, diffs, and file previews by default")
            }
            .titleExtra { resetIcon(wordWrap != true, label: "Reset word wrapping to default") { wordWrap = true } }
            SAdvanced {
                SRow("Separate fonts", "Set the prompt, code, and terminal fonts separately instead of one monospace font.") {
                    SSwitch(isOn: $separateFonts, label: "Separate fonts")
                }
                SRow("Font smoothing", "Use thinner grayscale text smoothing instead of the macOS default.") {
                    SSwitch(isOn: $fontSmoothing, label: "Font smoothing")
                }
            }
        }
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

    private func themeCard(id: String, name: String, accent: UInt32, theme: Binding<String>, removable: Bool) -> some View {
        let selected = themeName == id
        let pal = ThemeSphere.palette(id: id, accent: accent)
        let mode = theme.wrappedValue
        let lightOn = selected && mode != "dark"
        let darkOn = selected && mode != "light"
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                sphereButton(pal.light, dark: false, on: lightOn, badge: selected) { themeName = id; theme.wrappedValue = "light" }
                    .accessibilityLabel("Use \(name) light mode")
                sphereButton(pal.dark, dark: true, on: darkOn, badge: selected) { themeName = id; theme.wrappedValue = "dark" }
                    .accessibilityLabel("Use \(name) dark mode")
            }
            .padding(.top, 12)
            .frame(height: 80, alignment: .top)
            HStack(spacing: 8) {
                // Carte T3 : bouton « Use X theme » (suffixe « , currently active » sur le thème choisi).
                Button { themeName = id } label: {
                    Text(name).font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme)).frame(height: 20)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(selected ? "Use \(name) theme, currently active" : "Use \(name) theme")
                // Menu T3 d'un thème : Use for light / dark / both, Duplicate, Edit, Export theme file, Remove.
                Menu {
                    Button("Use for light") { themeName = id; theme.wrappedValue = "light" }
                    Button("Use for dark") { themeName = id; theme.wrappedValue = "dark" }
                    Button("Use for both") { themeName = id; theme.wrappedValue = "system" }
                    Divider()
                    Button("Duplicate") { duplicate(name: name, accent: accent) }
                    if removable, let ct = customThemes.first(where: { $0.name == name }) {
                        Button("Edit") { editingTheme = ct; creatingTheme = true }
                    }
                    Button("Export theme file") { exportTheme(customThemes.first(where: { $0.name == name }) ?? CustomTheme(name: name, accent: accent)) }
                    if removable {
                        Divider()
                        Button("Remove", role: .destructive) { removeCustom(name) }
                    }
                } label: {
                    LucideIcon(name: "copy", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Duplicate \(name)")
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .frame(height: 44)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 124)
        .padding(1)
        .background(SettingsColors.themeCard(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .sBorder(SettingsColors.themeCardBorder(scheme), radius: 12)
        // Pas de tap sur toute la carte : il avalait les clics du menu du thème (sphères et nom sélectionnent déjà).
    }

    private func sphereButton(_ s: ThemeSphere, dark: Bool, on: Bool, badge: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                s.frame(width: 52, height: 52)
                    .clipShape(Circle())
                    .padding(2)
                    .background(Circle().fill(scheme == .dark ? Color.black : Color.white))
                    .overlay(Circle().strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.1), lineWidth: 1))
                    .shadow(color: .black.opacity(dark ? 0.18 : 0.08), radius: 1, y: 1)
                if on { Circle().strokeBorder(SettingsColors.switchOn, lineWidth: 2).frame(width: 68, height: 68) }
                if on && badge {
                    LucideIcon(name: dark ? "moon" : "sun", size: 12)
                        .foregroundStyle(SettingsColors.strong(scheme))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(scheme == .dark ? Color.black : Color.white))
                        .overlay(Circle().strokeBorder(SettingsColors.themeCardBorder(scheme), lineWidth: 1))
                        .offset(x: 22, y: 22)
                }
            }
            .frame(width: 68, height: 68)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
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
        let families = NSFontManager.shared.availableFontFamilies.filter { fam in
            guard mono else { return true }
            return NSFont(name: fam, size: 12)?.isFixedPitch ?? false
                || fam.localizedCaseInsensitiveContains("mono") || fam.localizedCaseInsensitiveContains("code")
        }
        return Menu {
            Button(placeholder) { b.wrappedValue = "" }
            Divider()
            ForEach(families, id: \.self) { f in Button(f) { b.wrappedValue = f } }
        } label: {
            SDropdownLabel(text: b.wrappedValue.isEmpty ? placeholder : b.wrappedValue, width: 180)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(label ?? (mono ? "Monospace font family" : "Interface font family"))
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

    /// "Add theme" : importe un fichier JSON `{ "name": ..., "accent": "#RRGGBB" }`.
    private func importTheme() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = obj["name"] as? String else { NSSound.beep(); return }
        let hex = (obj["accent"] as? String ?? "#5D63E6").replacingOccurrences(of: "#", with: "")
        addCustom(CustomTheme(name: name, accent: UInt32(hex, radix: 16) ?? 0x5D63E6))
    }

    private func hexValue(_ c: Color) -> UInt32 {
        let ns = NSColor(c).usingColorSpace(.sRGB) ?? .systemIndigo
        return (UInt32(ns.redComponent * 255) << 16) | (UInt32(ns.greenComponent * 255) << 8) | UInt32(ns.blueComponent * 255)
    }

    /// Couleur d'accent courante, lisible par l'app.
    static func currentAccent() -> Color {
        let id = UserDefaults.standard.string(forKey: Pref.themeName) ?? "t3code"
        if let p = ThemePreset.all.first(where: { $0.id == id }) { return T3.hex(p.accent) }
        if id.hasPrefix("custom:"),
           let s = UserDefaults.standard.string(forKey: Pref.customThemes),
           let list = PrefJSON.decode(s, as: [CustomTheme].self),
           let t = list.first(where: { "custom:\($0.name)" == id }) {
            return T3.hex(t.accent)
        }
        return T3.hex(0x5D63E6)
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

    var body: some View {
        SSection("Composer") {
            SRow("Rich text composer", "Show formatted Markdown as you type.") { SSwitch(isOn: $richText, label: "Rich text composer") }
            SRow("Send shortcut", "Choose when Enter sends a prompt or inserts a new line") {
                SPicker(value: $sendShortcut, options: [("enter", "Enter"), ("cmdEnter", "⌘ + Enter")], width: 160, label: "Send shortcut")
            }
            SAdvanced {
                SRow("Show skills in slash menu", "Also include skills in the / command menu. Skills always appear when you type $.") { SSwitch(isOn: $showSkillsInSlash, label: "Show skills in slash menu") }
            }
        }
        SSection("Follow-ups") {
            SRow("Follow-up behavior", "Queue follow-ups while the agent runs or steer the current run. Press ⌘ + Enter to do the opposite for one message.") {
                SPicker(value: $followUp, options: [("steer", "Steer"), ("queue", "Queue")], width: 160, label: "Follow-up behavior")
            }
        }
        SSection("Subagents and side chats") {
            SRow("Open subagents and side chats in", "Where a click opens a subagent, a side chat, or a thread on a linked environment. ⌘-click or middle-click opens it in the main view instead.") {
                SPicker(value: $openSubagents, options: [("panel", "Side panel"), ("main", "Main view")], width: 160, label: "Open subagents and side chats in")
            }
        }
        SSection("Activity") {
            SRow("Tool calls in chat", "Hide the commands, edits, and searches agents run. Hide successful keeps failures. Zen shows only final answers. Approvals, questions, and errors always show.") {
                SPicker(value: $toolCalls, options: [("showAll", "Show all"), ("hideSuccessful", "Hide successful"), ("zen", "Zen")], width: 160, label: "Tool calls in chat")
            }
        }
        SSection("Screen reader") {
            SRow("Screen reader announcements", "What a screen reader hears from the open thread: a turn starting, needing you, and ending. Status and messages adds what the agent writes before its last message. Everything adds each step.") {
                SPicker(value: $srAnnouncements, options: [("off", "Off"), ("status", "Status only"), ("statusAndMessages", "Status and messages"), ("everything", "Everything")], width: 192, label: "Screen reader announcements")
            }
            SRow("Screen reader window title", "Start the window title with the thread's status, like Needs approval, and its name, so screen readers read them first when you switch apps. Taskbars, shared screens, and time trackers see it too.") {
                SSwitch(isOn: $srWindowTitle, label: "Screen reader window title")
            }
        }
    }
}

// ── Diffs & pull requests ──

struct DiffsSettingsPage: View {
    @AppStorage(Pref.diffLayout) private var layout = "stacked"
    @AppStorage(Pref.diffHideWhitespace) private var hideWhitespace = true
    @AppStorage(Pref.diffFileState) private var fileState = "collapsed"
    @AppStorage(Pref.diffColors) private var colors = "red-green"
    @AppStorage(Pref.openPanelsProactively) private var proactive = true
    @AppStorage(Pref.openPRsInApp) private var openInApp = true

    var body: some View {
        SSection("Diffs") {
            SRow("Diff layout", "Show diffs stacked or side by side. The toggle in the diff toolbar changes this too.") {
                SPicker(value: $layout, options: [("stacked", "Stacked"), ("split", "Side by side")], width: 160, label: "Diff layout")
            }
            SRow("Hide whitespace changes", "Set whether the diff panel ignores whitespace-only edits by default.") {
                SSwitch(isOn: $hideWhitespace, label: "Hide whitespace changes by default")
            }
            SRow("Default diff file state", "Start with files expanded or collapsed when opening diffs or a pull request's Code tab.") {
                SPicker(value: $fileState, options: [("collapsed", "Collapsed"), ("expanded", "Expanded")], width: 160, label: "Default diff file state")
            }
            SRow("Diff colors", "Choose colors for additions and deletions, including change counts.") {
                SPicker(value: $colors, options: [("red-green", "Red & green"), ("blue-orange", "Blue & orange")], width: 160, label: "Diff colors",
                        dots: colors == "blue-orange" ? [T3.hex(0xF97316), T3.hex(0x3B82F6)] : [T3.hex(0xEF4444), T3.hex(0x22C55E)])
            }
        }
        SSection("Pull requests") {
            SRow("Open pull requests and changes panels proactively", "Open linked pull requests first. Otherwise, open Changes for edits to at least 3 files or 50 lines.") {
                SSwitch(isOn: $proactive, label: "Open pull requests and changes panels proactively")
            }
            SRow("Open pull requests in Fondation", "Clicking a pull request link opens it in Fondation. Turn off to open pull request links like any other link, on your git host.") {
                SSwitch(isOn: $openInApp, label: "Open pull requests in Fondation")
            }
        }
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
        AVCaptureDevice.requestAccess(for: .audio) { granted in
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

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Input") {
            SStackRow(title: "Microphone", detail: "Voice input uses the first connected microphone in this list.", accessory: {
                SButton("", systemImage: "arrow.clockwise") { refreshMics() }
                    .accessibilityLabel("Refresh microphones")
            }) {
                VStack(spacing: 0) {
                    ForEach(Array(orderedMics.enumerated()), id: \.element.id) { i, m in
                        if i > 0 { Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1) }
                        micRow(i, m)
                    }
                }
                .padding(1)
                .sBorder(scheme == .dark ? Color.white.opacity(0.048) : Color.black.opacity(0.06), radius: 8)
            }
            SRow("Test microphone", micTestDetail) {
                SButton(tester.state == "recording" ? "Stop (\(tester.secondsLeft)s)" : "Record", systemImage: "mic") {
                    if tester.state == "recording" { tester.stopAndPlay() } else { tester.start() }
                }
                .disabled(tester.state == "playing")
            }
            SRow("Dictation shortcut", "Tap to toggle, hold to talk.") {
                SPicker(value: $dictationMode, options: [("auto", "Auto"), ("hold", "Hold"), ("toggle", "Toggle")], width: 160, label: "Dictation shortcut mode", details: ["auto": "Tap to toggle, hold to talk", "hold": "Record while held", "toggle": "Tap to start, tap to stop"])
            }
        }
        SSection("Transcription") {
            SRow("Transcribe with", "Where your speech is turned into text.") {
                SPicker(value: $transcriber, options: [("unset", "Not set"), ("apple", "macOS dictation (on device)"), ("whisper", "Whisper (local)")], width: 160, label: "Transcribe with", icon: transcriber == "unset" ? "mic-off" : "mic")
            }
            if transcriber == "apple" { VoiceLanguageRow(); TranscriptionTestRow() }
            if transcriber == "whisper" { VoiceLocalModelRows() }
            SRow("Silence filtering", "Skip silence and background noise before transcribing.") { SSwitch(isOn: $silenceFiltering, label: "Silence filtering") }
            SRow("Remove filler words", "Drop \u{201C}um\u{201D} and \u{201C}uh\u{201D} from transcripts.") { SSwitch(isOn: $removeFillers, label: "Remove filler words") }
        }
        SSection("Dictionary") {
            SStackRow("Your dictionary", "Names and terms to spell your way, saved on this device.") {
                SStringList(json: $dictionaryJSON, placeholder: "Add words, separated by commas", fieldLabel: "Add a word or phrase to the dictionary")
            }
            SStackRow("Shared dictionary", "Used by everyone who dictates on this environment.") {
                SStringList(json: $sharedDictionaryJSON, placeholder: "Add words, separated by commas", fieldLabel: "Add a word or phrase to the shared dictionary")
            }
        }
        .task { await loadShared() }
        .onChange(of: sharedDictionaryJSON) { _, v in
            guard sharedLoaded else { return }
            Task { await store.putKV("voice.sharedDictionary", json: Data((v.isEmpty ? "[]" : v).utf8)) }
        }
        SSection("Cleanup") {
            SRow("Clean up transcripts", "Off by default. Sends the transcript and nearby draft text, never audio, to the cleanup model.") {
                SSwitch(isOn: $cleanup, label: "Clean up transcripts")
            }
            if cleanup { VoiceCleanupExtraRows(store: store) }
        }
        SSection("Read aloud") {
            SRow("Speech provider", "Read completed replies with the play button beside Copy. Hosted providers receive the response text through the selected environment; a local model runs on it.") {
                SPicker(value: $readAloud, options: [("off", "Off"), ("system", "System voices")], width: 160, label: "Read-aloud provider")
            }
            if readAloud == "system" { ReadAloudSystemRows() }
        }
        .onAppear { refreshMics() }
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
        if let d = await store.fetchKV("voice.sharedDictionary"), let s = String(data: d, encoding: .utf8) {
            sharedDictionaryJSON = s
        }
        sharedLoaded = true
    }
}

// ── SnapShots ──

struct SnapshotsSettingsPage: View {
    @AppStorage(Pref.snapshots) private var enabled = true
    var body: some View {
        SSection("SnapShots") {
            SRow("SnapShots", "Capture a window and attach it to your current draft.") { SSwitch(isOn: $enabled, label: "Enable snapshots") }
        }
    }
}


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
            Circle().fill(c(0x4F46E5, 0x8B9CFF)).frame(width: 12, height: 12).offset(x: 223, y: 110)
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

/// Sphère floue d'un thème (deux dégradés radiaux, flou 3 px, échelle 1.1), comme T3.
struct ThemeSphere: View {
    let bg: UInt32
    let main: UInt32
    let second: UInt32
    let dark: Bool
    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let c1 = dark ? UnitPoint(x: 0.28, y: 0.78) : UnitPoint(x: 0.72, y: 0.22)
            let c2 = dark ? UnitPoint(x: 0.82, y: 0.18) : UnitPoint(x: 0.18, y: 0.82)
            let r1 = w * hypot(max(c1.x, 1 - c1.x), max(c1.y, 1 - c1.y))
            let r2 = w * hypot(max(c2.x, 1 - c2.x), max(c2.y, 1 - c2.y))
            ZStack {
                T3.hex(bg)
                RadialGradient(stops: [.init(color: T3.hex(second).opacity(0.45), location: 0), .init(color: T3.hex(second).opacity(0), location: 0.55)], center: c2, startRadius: 0, endRadius: r2)
                RadialGradient(stops: [.init(color: T3.hex(main), location: 0), .init(color: T3.hex(main).opacity(dark ? 0.62 : 0.72), location: 0.28), .init(color: T3.hex(main).opacity(0), location: 0.58)], center: c1, startRadius: 0, endRadius: r1)
            }
            .blur(radius: 3)
            .scaleEffect(1.1)
        }
    }

    static func palette(id: String, accent: UInt32) -> (light: ThemeSphere, dark: ThemeSphere) {
        let table: [String: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)] = [
            "t3code": (0xFDFDFD, 0xF4F4F5, 0x4F46E5, 0x0A0A0A, 0x1C1C1F, 0x8B9CFF),
            "t3chat": (0xFDF9FD, 0xDB2777, 0xDB2777, 0x1B171F, 0xA3004C, 0xA3004C),
            "grove": (0xF5F9F6, 0x1B7D50, 0x8F6410, 0x17221D, 0x69D69A, 0xE3B34E),
            "ocean": (0xF7F9F9, 0x2672AF, 0x0A6F75, 0x141C25, 0x70B9EE, 0x5BD0D6),
            "ember": (0xFAF9F7, 0xAE552A, 0xB23535, 0x231A17, 0xF09A64, 0xF78A7A),
            "iris": (0xF9F9FA, 0x7253B9, 0xA82C87, 0x191623, 0x9D7DF2, 0xF099D8),
        ]
        let t = table[id] ?? (0xFAFAFA, accent, accent, 0x141414, accent, accent)
        return (ThemeSphere(bg: t.0, main: t.1, second: t.2, dark: false), ThemeSphere(bg: t.3, main: t.4, second: t.5, dark: true))
    }
}
