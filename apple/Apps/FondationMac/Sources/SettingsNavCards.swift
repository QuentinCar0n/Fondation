import FondationKit
import SwiftUI

// Barre latérale des réglages Mac, même langage que l'iPhone : carte du compte, carte
// « Customize Fondation », cartes groupées d'icônes au trait, « Log out » en bas.
// Page Customize : Providers, MCP servers, Skills et connecteurs.

/// Fond des cartes de la barre latérale.
enum SettingsNavStyle {
    static func card(_ s: ColorScheme) -> Color {
        T3.theme == .t3 ? (s == .dark ? T3.hex(0x1C1C1E) : T3.hex(0xFFFFFF)) : T3.cardBg(s)
    }
    static func border(_ s: ColorScheme) -> Color { T3.fg(s).opacity(s == .dark ? 0.06 : 0.08) }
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
    var body: some View { Rectangle().fill(T3.fg(scheme).opacity(0.07)).frame(height: 0.5).padding(.leading, 40) }
}

/// Carte du compte pendant la lecture du Trousseau (hors fil principal) : même gabarit, nom en attente.
struct SettingsNavAccountLoading: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(SettingsColors.muted(scheme).opacity(0.2)).frame(width: 28, height: 28)
            Text("Account").font(SFont.ui(13.5, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            Spacer(minLength: 6)
            ProgressView().controlSize(.mini)
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: 46)
        .background(SettingsNavStyle.card(scheme))
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(SettingsNavStyle.border(scheme), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Account, loading")
    }
}

/// Page Account pendant la lecture du Trousseau.
struct SettingsAccountLoadingPage: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("One moment while your account loads.").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }
}

/// Carte du compte Fondation : initiales, « Account », nom, chevron.
struct SettingsNavAccountCard: View {
    @Environment(\.colorScheme) private var scheme
    let selected: Bool
    let action: () -> Void
    @State private var account = AccountStore.shared

    /// Ligne principale : nom affiché, sinon partie locale de l'e-mail (jamais l'adresse tronquée au milieu).
    private var name: String {
        guard account.isSignedIn else { return "Sign in" }
        guard let p = account.profile else { return "Signed in" }
        let display = p.displayName.trimmingCharacters(in: .whitespaces)
        if !display.isEmpty { return display }
        let local = p.email.split(separator: "@").first.map(String.init) ?? ""
        return local.isEmpty ? "Signed in" : local
    }

    /// Ligne secondaire : « Fondation account » connecté, invitation sinon.
    private var subtitle: String {
        account.isSignedIn ? "Fondation account" : "Sync across devices"
    }

    private var initials: String {
        guard account.isSignedIn, let p = account.profile else { return "" }
        return T3.monogram(p.displayName.isEmpty ? p.email : p.displayName)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(T3.accent(scheme))
                    if account.isSignedIn, let photo = account.avatarImage {
                        // Photo du compte, synchronisée par etag.
                        Image(decorative: photo, scale: 1).resizable().interpolation(.high).scaledToFill().clipShape(Circle())
                    } else if initials.isEmpty {
                        Image(systemName: "person.fill").font(.system(size: 10, weight: .semibold))
                    } else {
                        Text(initials).font(.system(size: 11, weight: .semibold))
                    }
                }
                .foregroundStyle(T3.onAccent(scheme))
                .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(SFont.ui(13.5, selected ? .semibold : .medium)).foregroundStyle(SettingsColors.strong(scheme))
                        .lineLimit(1).truncationMode(.tail)
                    Text(subtitle).font(SFont.ui(11.5)).foregroundStyle(SettingsColors.muted(scheme))
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(SettingsColors.muted(scheme).opacity(0.6))
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .frame(height: 46)
            .background(selected ? SettingsColors.strong(scheme).opacity(0.07) : .clear)
            .background(SettingsNavStyle.card(scheme))
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(SettingsNavStyle.border(scheme), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Account, \(name)")
        .help(account.profile?.email ?? "Account")
    }
}

/// Carte « Customize Fondation ».
struct SettingsNavCustomizeCard: View {
    @Environment(\.colorScheme) private var scheme
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3").font(.system(size: 14)).foregroundStyle(SettingsColors.strong(scheme)).frame(width: 18, height: 18)
                // Même famille que les lignes de la barre (SF), pas le serif optionnel des titres de page ;
                // sous-titre court qui tient sans troncature dans la largeur de la carte.
                VStack(alignment: .leading, spacing: 2) {
                    Text("Customize Fondation").font(SFont.ui(13.5, selected ? .semibold : .medium)).foregroundStyle(SettingsColors.strong(scheme))
                        .lineLimit(1)
                    Text("Providers, tools, memory").font(SFont.ui(11.5)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(SettingsColors.muted(scheme).opacity(0.6))
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            .background(selected ? SettingsColors.strong(scheme).opacity(scheme == .dark ? 0.1 : 0.065) : .clear)
            .background(SettingsNavStyle.card(scheme))
            .clipShape(RoundedRectangle(cornerRadius: SettingsNavStyle.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: SettingsNavStyle.radius, style: .continuous).strokeBorder(SettingsNavStyle.border(scheme), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Customize Fondation. Providers, tools, memory")
    }
}

/// « Log out » : déconnecte le compte Fondation (confirmation).
struct SettingsNavLogOut: View {
    @Environment(\.colorScheme) private var scheme
    @State private var confirm = false
    var body: some View {
        Button { confirm = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.portrait.and.arrow.right").font(.system(size: 13)).frame(width: 18)
                Text("Log out").font(SFont.ui(13.5))
                Spacer()
            }
            .foregroundStyle(T3.removed)
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(SettingsNavStyle.card(scheme))
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(SettingsNavStyle.border(scheme), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Log out")
        .confirmationDialog("Log out of Fondation?", isPresented: $confirm) {
            Button("Log out", role: .destructive) { Task { await AccountStore.shared.signOut() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This Mac stops using Fondation Connect until you sign in again. Local environments keep working.")
        }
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
        VStack(alignment: .leading, spacing: 20) {
            Text("Customize Fondation").font(T3.heading(20, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                .padding(.horizontal, 4)
            SettingsNavCard {
                row("Providers", symbol: "cpu.fill", color: T3.hex(0xD97757),
                    value: store.providers.isEmpty ? nil : "\(store.providers.count) added") { open(.providers) }
                SettingsNavSeparator().padding(.leading, 12)
                row("MCP servers", symbol: "server.rack", color: T3.hex(0x30B05A),
                    value: "\(store.mcpServers.count) added") { open(.tools) }
                SettingsNavSeparator().padding(.leading, 12)
                // Fondation : sauvegarde des conversations et mémoire des agents (SettingsMemory.swift).
                row("Memory", symbol: "brain.head.profile.fill", color: T3.hex(0x8E6CF0),
                    value: ConversationMemoryModel.shared.status.map { $0.config.enabled ? "On" : "Off" }) { open(.memory) }
                SettingsNavSeparator().padding(.leading, 12)
                // Home Screen widgets for iPhone and iPad (SettingsWidgets.swift).
                row("Widgets", symbol: "square.grid.2x2.fill", color: T3.hex(0x0A84FF), value: nil) { showWidgets = true }
                SettingsNavSeparator().padding(.leading, 12)
                row("Skills", symbol: "wand.and.sparkles", color: T3.hex(0x3B82F6), value: skills.map { "\($0.count)" }, action: nil)
                if let skills, !skills.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(skills.prefix(allSkills ? skills.count : 8)) { s in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(s.name).font(.system(size: 12.5, weight: .medium, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
                                Text(s.description).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(s.scope).font(T3.status(11)).foregroundStyle(SettingsColors.muted(scheme))
                            }
                        }
                        if skills.count > 8 {
                            Button(allSkills ? "Show fewer" : "Show all \(skills.count)") { allSkills.toggle() }
                                .buttonStyle(.plain).font(SFont.ui(12.5, .medium)).foregroundStyle(T3.accent(scheme))
                                .padding(.top, 2)
                        }
                    }
                    .padding(.leading, 62).padding(.trailing, 16).padding(.bottom, 12)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Connectors").font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                    Spacer()
                    Button("Manage") { open(.connectors) }.buttonStyle(.plain).font(SFont.ui(12.5, .medium)).foregroundStyle(T3.accent(scheme))
                }
                .padding(.horizontal, 4)
                SettingsNavCard {
                    Button { open(.connectors) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "link").font(.system(size: 14)).foregroundStyle(SettingsColors.strong(scheme)).frame(width: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Email, Calendar, Contacts, Reminders, Passwords, Health, Finances, Location")
                                    .font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(2)
                                Text("Let agents read the data you allow.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(SettingsColors.muted(scheme).opacity(0.6))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .task {
            await store.refreshProviders()
            await store.refreshAdminData()
            skills = await store.fetchComposerCatalog(projectId: nil).skills
        }
        .sheet(isPresented: $showWidgets) { WidgetsSettingsSheet(baseURL: store.baseURL) }
    }

    /// Ligne d'en-tête sans action (Skills) : pas de bouton désactivé, qui griserait la ligne.
    @ViewBuilder
    private func row(_ title: String, symbol: String, color: Color, value: String?, action: (() -> Void)?) -> some View {
        let label = HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(
                LinearGradient(colors: [color.mix(with: .white, by: 0.18), color], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .symbolRenderingMode(.hierarchical)
            Text(title).font(SFont.ui(13.5)).foregroundStyle(SettingsColors.strong(scheme))
            Spacer(minLength: 0)
            if let value { Text(value).font(T3.status(12.5)).foregroundStyle(SettingsColors.muted(scheme)) }
            if action != nil {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(SettingsColors.muted(scheme).opacity(0.6))
            }
        }
        .padding(.horizontal, 14).frame(height: 46)
        .contentShape(Rectangle())
        if let action {
            Button(action: action) { label }
                .buttonStyle(.plain)
                .accessibilityLabel([title, value].compactMap { $0 }.joined(separator: ", "))
        } else {
            label
                .accessibilityElement(children: .combine)
                .accessibilityLabel([title, value].compactMap { $0 }.joined(separator: ", "))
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
        T3.fg(scheme).opacity(focused ? (scheme == .dark ? 0.08 : 0.05) : hover ? (scheme == .dark ? 0.07 : 0.045) : (scheme == .dark ? 0.05 : 0.035))
    }
    private var stroke: Color {
        focused ? T3.accent(scheme).opacity(0.55) : SettingsNavStyle.border(scheme)
    }

    var body: some View {
        HStack(spacing: 7) {
            LucideIcon(name: "search", size: 14)
                .foregroundStyle(SettingsColors.muted(scheme).opacity(focused ? 1 : 0.85))
            TextField("", text: $text, prompt: Text("Search").foregroundColor(SettingsColors.muted(scheme)))
                .textFieldStyle(.plain)
                .font(SFont.ui(13.5))
                .foregroundStyle(SettingsColors.strong(scheme))
                .focused($focused)
                .onSubmit(onSubmit)
                .onExitCommand { if text.isEmpty { focused = false } else { text = "" } }
                .accessibilityLabel("Search settings")
            if text.isEmpty {
                Text("/").font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 18, height: 18)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(SettingsColors.kbd(scheme)))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(SettingsNavStyle.border(scheme), lineWidth: 0.5))
                    .opacity(focused ? 0 : 1)
                    .accessibilityHidden(true)
            } else {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12))
                        .foregroundStyle(SettingsColors.muted(scheme).opacity(0.8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 8)
        .frame(height: 34)
        .background(Capsule().fill(fill))
        .overlay(Capsule().strokeBorder(stroke, lineWidth: focused ? 1 : 0.75))
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: focused)
        .animation(.easeOut(duration: 0.12), value: hover)
        .onAppear {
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
