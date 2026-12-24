import FondationKit
import SwiftUI

// Champ de recherche de la barre latérale des réglages, page Customize (Providers, MCP servers,
// Memory, Connectors, Widgets, Skills) et briques héritées des anciennes cartes de navigation.

/// Fond des cartes de la barre latérale.
enum SettingsNavStyle {
    static func card(_ s: ColorScheme) -> Color {
        FStyle.theme == .fondation ? (s == .dark ? FStyle.hex(0x1C1C1E) : FStyle.hex(0xFFFFFF)) : FStyle.cardBg(s)
    }
    static func border(_ s: ColorScheme) -> Color { FStyle.fg(s).opacity(s == .dark ? 0.06 : 0.08) }
    static let radius: CGFloat = 14
}

struct SettingsNavCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsNavStyle.card(scheme))
            .clipShape(RoundedRectangle(cornerRadius: SettingsNavStyle.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: SettingsNavStyle.radius, style: .continuous)
                .strokeBorder(SettingsNavStyle.border(scheme), lineWidth: 1))
    }
}

/// Trait inséré après l'icône (12 + 18 + 10).
struct SettingsNavSeparator: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View { Rectangle().fill(FStyle.fg(scheme).opacity(0.07)).frame(height: 0.5).padding(.leading, 40) }
}

/// Page Account pendant la lecture du Trousseau.
struct SettingsAccountLoadingPage: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("One moment while your account loads.").settingsFont(13).foregroundStyle(SettingsColors.muted(scheme))
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }
}

// MARK: - Customize

struct CustomizeSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let open: (SettingsPage) -> Void
    @State private var skills: [ComposerCatalogEntry]?
    @State private var allSkills = false
    @State private var showWidgets = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SSection("Customize Fondation", info: "What your agents can use: models, tools, memory and personal data.") {
                SRow("Providers", info: "Agents and models Fondation can run, with their sign-in and limits.") {
                    trailing(store.providers.isEmpty ? nil : "\(store.providers.count) added") { open(.providers) }
                }
                SRow("Accounts", info: "Claude and Codex accounts, what they share, and what happens at a limit.") {
                    trailing(store.providerAccounts.count > 1 ? "\(store.providerAccounts.count) accounts" : nil) { open(.accounts) }
                }
                SRow("MCP servers", info: "Tools agents can call during a chat.") {
                    trailing("\(store.mcpServers.count) added") { open(.tools) }
                }
                // Fondation : sauvegarde des conversations et mémoire des agents (SettingsMemory.swift).
                SRow("Memory", info: "Conversation backup and the notes agents keep between chats.") {
                    trailing(CentralMemoryModel.shared.rowValue) { open(.memory) }
                }
                SRow("Connectors", info: "Email, Calendar, Contacts, Reminders, Passwords, Health, Finances and Location. Agents read only the data you allow.") {
                    trailing(nil, title: "Manage") { open(.connectors) }
                }
                // Home Screen widgets for iPhone and iPad (SettingsWidgets.swift).
                SRow("Widgets", info: "Home Screen widgets for iPhone and iPad.") {
                    SButton("Edit") { showWidgets = true }
                }
            }
            SSection("Skills", info: "Instructions agents load when a task needs them.") {
                if let skills, !skills.isEmpty {
                    ForEach(skills.prefix(allSkills ? skills.count : 8)) { s in
                        SRow(s.name, Self.firstSentence(s.description)) {
                            Text(s.scope).settingsFont(12.5).foregroundStyle(SettingsColors.muted(scheme))
                        }
                    }
                    if skills.count > 8 {
                        SRow(allSkills ? "Showing all \(skills.count) skills" : "\(skills.count - 8) more skills") {
                            SButton(allSkills ? "Show fewer" : "Show all") { allSkills.toggle() }
                        }
                    }
                } else {
                    SRow(skills == nil ? "Loading skills" : "No skills found", skills == nil ? "" : "Skills from your agents and projects appear here.")
                }
            }
        }
        .task(id: store.baseURL) { await CentralMemoryModel.shared.loadSummary(store.baseURL) }
        .task {
            await store.refreshProviders()
            await store.refreshAdminData()
            skills = await store.fetchComposerCatalog(projectId: nil).skills
        }
        .sheet(isPresented: $showWidgets) { WidgetsSettingsSheet(baseURL: store.baseURL) }
    }

    /// Première phrase d'une description de skill (les descriptions complètes font souvent un paragraphe).
    static func firstSentence(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = t.range(of: ". "), t.distance(from: t.startIndex, to: r.lowerBound) < 180 { return String(t[..<r.lowerBound]) + "." }
        return t.count > 180 ? String(t.prefix(177)) + "..." : t
    }

    /// Valeur atténuée puis bouton d'ouverture de la page.
    private func trailing(_ value: String?, title: String = "Open", action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            if let value { Text(value).settingsFont(13).foregroundStyle(SettingsColors.muted(scheme)) }
            SButton(title, action: action)
        }
    }
}

/// Champ de recherche de la barre latérale des réglages : pilule remplie, loupe, indication « / »
/// à droite (masquée pendant la saisie, remplacée par un bouton d'effacement), survol et focus.
/// « / » hors d'un champ texte donne le focus au champ ; Échap le vide puis le quitte.
struct SettingsNavSearchField: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var text: String
    var onSubmit: () -> Void = {}
    @FocusState private var focused: Bool
    @State private var hover = false
    @State private var monitor: Any?

    private var fill: Color {
        focused || hover ? SettingsColors.fillHover(scheme) : SettingsColors.fill(scheme)
    }
    private var stroke: Color {
        focused ? SettingsColors.switchOn.opacity(0.6) : .clear
    }

    var body: some View {
        HStack(spacing: 7) {
            LucideIcon(name: "search", size: 14)
                .foregroundStyle(SettingsColors.muted(scheme).opacity(focused ? 1 : 0.85))
            TextField("", text: $text, prompt: Text("Search").foregroundColor(SettingsColors.muted(scheme)))
                .textFieldStyle(.plain)
                .settingsFont(14)
                .foregroundStyle(SettingsColors.strong(scheme))
                .focused($focused)
                .onSubmit(onSubmit)
                .onExitCommand { if text.isEmpty { focused = false } else { text = "" } }
                .accessibilityLabel("Search settings")
            if text.isEmpty {
                Text("/").glyphFont(11, weight: .semibold, design: .rounded)
                    .foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 18, height: 18)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(SettingsColors.kbd(scheme)))
                    .opacity(focused ? 0 : 1)
                    .accessibilityHidden(true)
            } else {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").glyphFont(12)
                        .foregroundStyle(SettingsColors.muted(scheme).opacity(0.8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fill))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(stroke, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onTapGesture { focused = true }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: focused)
        .animation(.easeOut(duration: 0.12), value: hover)
        .onAppear {
            // The cursor leaves the window behind (sidebar search, composer) for Settings.
            DispatchQueue.main.async { focused = true }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.charactersIgnoringModifiers == "/",
                      event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                      !(event.window?.firstResponder is NSText) else { return event }
                focused = true
                return nil
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
