import SwiftUI
import FondationKit

// Briques des réglages iOS, copiées des composants de l'app iOS de T3 :
// ListSection.tsx, ListRowLayout.tsx, ListChoiceRow.tsx, ListToggleRow.tsx, SettingsRow.tsx.
// Mesures T3 : typography.ts (body 16/23, footnote 14/19, label 13/17), designTokens.ts (carte 24 pt),
// pages en ScrollView "gap-3 px-5 pt-4". Pas de List : chaque ligne a une structure fixe, donc pas
// d'auto-dimensionnement de cellules UICollectionView au défilement (coût vu au profil, ios/perf.md).

enum MSType {
    static let body = Font.system(size: 16)
    static let bodyLineSpacing: CGFloat = 23 - 19.1
    static let footnote = Font.system(size: 14)
    static let footnoteMedium = Font.system(size: 14, weight: .medium)
    static let label = Font.system(size: 13)
    static let caption = Font.system(size: 12)
    static let headline = Font.system(size: 18)
}

/// Page de réglages T3 : défilement vertical, marges 20 pt, espacement de sections réglable.
struct MSPage<Content: View>: View {
    var spacing: CGFloat = 10.5
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) { content }
                .padding(.horizontal, 17.5)
                .padding(.top, 14)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
        .background(T3M.screen.ignoresSafeArea())
        .tint(T3M.primary)
        .foregroundStyle(T3M.fg)
    }
}

/// Ancien nom gardé pour les vues d'autres zones qui l'emploient encore.
typealias MSList<Content: View> = MSPage<Content>

/// En-tête de section T3 (footnote, medium, gris, px-2).
struct MSHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(MSType.footnoteMedium).foregroundStyle(T3M.muted)
            .padding(.horizontal, 7)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Texte d'aide sous un groupe (px-2 text-sm text-foreground-muted).
struct MSNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(MSType.footnote).foregroundStyle(T3M.muted)
            .lineSpacing(19 - 16.7)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 7)
    }
}

/// ListSection : titre (optionnel, avec élément de fin), carte arrondie 24 pt, pied (optionnel).
struct MSSection<Content: View, Trailing: View>: View {
    var title: String?
    var titleIcon: String?
    var footer: String?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    init(_ title: String? = nil, titleIcon: String? = nil, footer: String? = nil,
         @ViewBuilder trailing: () -> Trailing = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title
        self.titleIcon = titleIcon
        self.footer = footer
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        if let titleIcon { Image(systemName: titleIcon).font(.system(size: 13)).foregroundStyle(T3M.muted) }
                        Text(title).font(MSType.footnoteMedium).foregroundStyle(T3M.muted).lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    trailing
                }
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(T3M.groupedCard)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            if let footer {
                Text(footer).font(MSType.footnote).foregroundStyle(T3M.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
            }
        }
    }
}

/// border-t border-border-subtle entre deux lignes d'une carte.
struct MSSeparator: View {
    var body: some View { Rectangle().fill(T3M.borderSubtle).frame(height: 1) }
}

/// ListRowLayout : icône 22 pt dans 24, libellé body, description footnote, détail à droite, accessoire.
struct MSRowLayout<Accessory: View>: View {
    var icon: String?
    let label: String
    var description: String?
    var detail: String?
    var disabled = false
    var danger = false
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 10.5) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(danger ? T3M.danger : T3M.fg)
                    .frame(width: 21, height: 21)
            }
            // Hauteurs de ligne T3 : body 16/23, footnote 14/19.
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(MSType.body).foregroundStyle(danger ? T3M.danger : T3M.fg)
                    .lineSpacing(MSType.bodyLineSpacing).padding(.vertical, 2)
                    .fixedSize(horizontal: false, vertical: true)
                if let description {
                    Text(description).font(MSType.footnote).foregroundStyle(T3M.muted)
                        .lineSpacing(2.3).padding(.vertical, 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let detail {
                Text(detail).font(MSType.footnote).foregroundStyle(T3M.muted)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 140, alignment: .trailing)
            }
            accessory
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10.5)
        .frame(minHeight: description == nil ? 49 : 63)
        .opacity(disabled ? 0.45 : 1)
    }
}

extension MSRowLayout where Accessory == EmptyView {
    init(icon: String? = nil, label: String, description: String? = nil, detail: String? = nil, disabled: Bool = false) {
        self.init(icon: icon, label: label, description: description, detail: detail, disabled: disabled) { EmptyView() }
    }
}

struct MSChevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.chevron)
    }
}

/// ListChoiceRow : choix exclusif avec coche bleue à droite (rôle radio).
struct MSChoice: View {
    let label: String
    var description: String? = nil
    let selected: Bool
    var separated = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator() }
            Button(action: action) {
                MSRowLayout(label: label, description: description, disabled: disabled) {
                    ZStack {
                        if selected {
                            Image(systemName: "checkmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.primary)
                        }
                    }
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
            .disabled(disabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityHint(description ?? "")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        }
    }
}

/// Groupe de choix T3 (chaque ligne après la première porte un trait de séparation).
struct MSChoiceGroup<ID: Hashable>: View {
    let options: [(ID, String, String?)]
    let selection: ID?
    var disabled = false
    let onSelect: (ID) -> Void
    var body: some View {
        ForEach(Array(options.enumerated()), id: \.offset) { i, o in
            MSChoice(label: o.1, description: o.2, selected: selection == o.0, separated: i > 0, disabled: disabled) { onSelect(o.0) }
        }
    }
}

/// ListToggleRow / SettingsSwitchRow.
struct MSSwitch: View {
    var icon: String? = nil
    let label: String
    var subtitle: String? = nil
    @Binding var isOn: Bool
    var separated = false
    var disabled = false

    init(icon: String? = nil, label: String, subtitle: String? = nil, isOn: Binding<Bool>, separated: Bool = false, disabled: Bool = false) {
        self.icon = icon
        self.label = label
        self.subtitle = subtitle
        self._isOn = isOn
        self.separated = separated
        self.disabled = disabled
    }

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator() }
            MSRowLayout(icon: icon, label: label, description: subtitle, disabled: disabled) {
                Toggle(label, isOn: $isOn)
                    .labelsHidden()
                    .tint(T3M.primary)
                    .disabled(disabled)
                    .accessibilityLabel(label)
                    .accessibilityHint(subtitle ?? "")
            }
        }
    }
}

/// SettingsRow : ligne qui pousse une page, valeur à droite et chevron.
struct MSLinkRow<Destination: View>: View {
    var icon: String? = nil
    let label: String
    var value: String? = nil
    var description: String? = nil
    var separated = false
    var disabled = false
    @ViewBuilder var destination: Destination

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator() }
            NavigationLink { destination.modifier(MobileHidesDock()) } label: {
                MSRowLayout(icon: icon, label: label, description: description, detail: value, disabled: disabled) { MSChevron() }
                    .contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
            .disabled(disabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([label, value ?? description].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(.isButton)
        }
    }
}

/// Ligne bouton (SettingsRow avec onPress, SettingsActionRow).
struct MSActionRow: View {
    var icon: String? = nil
    let label: String
    var description: String? = nil
    var value: String? = nil
    var separated = false
    var disabled = false
    var danger = false
    var chevron = true
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator() }
            Button(action: action) {
                MSRowLayout(icon: icon, label: label, description: description, detail: value, disabled: disabled, danger: danger) {
                    if chevron { MSChevron() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
            .disabled(disabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([label, value ?? description].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(.isButton)
        }
    }
}

/// Bouton texte bleu T3 (Button tone="text").
struct MSTextButton: View {
    let label: String
    var disabled = false
    var fullWidth = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(label).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.primary)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 48)
                .padding(.horizontal, 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }
}

/// Retour visuel d'appui des RowPressable de T3 (fond bg-subtle-strong).
struct MSPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.white.opacity(0.06) : Color.clear)
    }
}

/// Liste de choix poussée (Language…).
struct MSChoicePage: View {
    let title: String
    let options: [(String, String, String?)]
    @Binding var selection: String
    var body: some View {
        MSPage {
            MSSection { MSChoiceGroup(options: options, selection: selection) { selection = $0 } }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Filtre environnements et projets (settings-environment-filter.tsx)

/// Sélection partagée par les pages de réglages : environnement (un seul, celui du daemon) et projet.
@MainActor
@Observable
final class MSFilter {
    static let shared = MSFilter()
    var allEnvironments = true
    var projectId: String?
}

/// Bouton "Filter settings environments and projects" de la barre de navigation.
struct MSFilterMenu: View {
    @Bindable var store: FondationStoreViewModel
    @State private var filter = MSFilter.shared

    var body: some View {
        let host = store.shell?.environment.hostname ?? "This Mac"
        let projects = store.shell?.projects ?? []
        Menu {
            Menu {
                MSMenuCheck(title: "All connected environments", on: filter.allEnvironments) { filter.allEnvironments = true }
                MSMenuCheck(title: host, on: !filter.allEnvironments) { filter.allEnvironments = false }
            } label: { Text("All environments") }
            Menu {
                MSMenuCheck(title: "All projects", on: filter.projectId == nil) { filter.projectId = nil }
                ForEach(projects) { p in
                    MSMenuCheck(title: p.name, on: filter.projectId == p.id) { filter.projectId = p.id }
                }
            } label: { Text(projects.first { $0.id == filter.projectId }?.name ?? "All projects") }
        } label: {
            Image(systemName: filter.projectId == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(T3M.fg)
        }
        .accessibilityLabel("Filter settings environments and projects")
    }
}

/// Entrée de menu avec coche (state "on" des menus natifs de T3).
struct MSMenuCheck: View {
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            if on { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }
}

extension View {
    /// Barre d'une page de réglages : titre centré et, au besoin, le filtre à droite.
    func msPageChrome(_ title: String, store: FondationStoreViewModel? = nil) -> some View {
        self.navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let store {
                    ToolbarItem(placement: .topBarTrailing) { MSFilterMenu(store: store) }
                }
            }
    }
}

/// Réglage d'environnement stocké dans le KV de fondationd (clés "settings.*").
@MainActor
@Observable
final class MSServerPrefs {
    var values: [String: Bool] = [:]
    var strings: [String: String] = [:]
    var loaded = false

    func load(_ store: FondationStoreViewModel, bools: [String: Bool], strings defaults: [String: String] = [:]) async {
        guard !loaded else { return }
        await withTaskGroup(of: (String, Data?).self) { group in
            for k in Array(bools.keys) + Array(defaults.keys) {
                group.addTask { (k, await store.fetchKV("settings.\(k)")) }
            }
            for await (k, data) in group {
                if let d = bools[k] {
                    values[k] = data.flatMap { try? JSONDecoder().decode(Bool.self, from: $0) } ?? d
                } else if let d = defaults[k] {
                    strings[k] = data.flatMap { try? JSONDecoder().decode(String.self, from: $0) } ?? d
                }
            }
        }
        loaded = true
    }

    func bool(_ store: FondationStoreViewModel, _ key: String) -> Binding<Bool> {
        Binding(get: { self.values[key] ?? false }, set: { v in
            self.values[key] = v
            Task { _ = await store.putKV("settings.\(key)", json: (try? JSONEncoder().encode(v)) ?? Data()) }
        })
    }

    func string(_ store: FondationStoreViewModel, _ key: String) -> Binding<String> {
        Binding(get: { self.strings[key] ?? "" }, set: { v in
            self.strings[key] = v
            Task { _ = await store.putKV("settings.\(key)", json: (try? JSONEncoder().encode(v)) ?? Data()) }
        })
    }

    func set(_ store: FondationStoreViewModel, _ key: String, _ v: String) { string(store, key).wrappedValue = v }
}

// MARK: - Liste Settings (SettingsRouteScreen.tsx, SettingsList)

/// Liste de l'onglet Settings : sections T3 (gap-4 px-5 pt-4), lignes SettingsRow de hauteur fixe 56 pt.
/// Pas de List : aucune mesure de cellule au défilement, l'arbre est construit une fois.
struct MSIndexList: View {
    @Bindable var store: FondationStoreViewModel
    let query: String
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenRaw = ""

    struct Item: Identifiable, Equatable {
        let title: String
        let icon: String
        var enabled = true
        var value: String?
        var id: String { title }
    }

    private var groups: [(String?, [Item])] {
        let live = store.isConnected
        let hidden = Set(hiddenRaw.split(separator: ",").map(String.init))
        let overflow = MobileNavigationTabsSettings.entries.filter { hidden.contains($0.id) }.map { Item(title: $0.id, icon: $0.icon) }
        return [
            (nil, overflow),
            ("Connections", [Item(title: "Fondation Account", icon: "globe", value: MobileAccountPresentation.settingsValue(AccountStore.shared)),
                             Item(title: "Environments", icon: "desktopcomputer", value: store.shell == nil ? "0" : "1"),
                             Item(title: "Notifications", icon: "bell.badge")]),
            (nil, [Item(title: "General", icon: "gearshape"), Item(title: "Appearance", icon: "paintbrush"),
                   Item(title: "Thread rows", icon: "text.alignleft"), Item(title: "Chat", icon: "bubble.left.and.bubble.right"),
                   Item(title: "Navigation tabs", icon: "line.3.horizontal"), Item(title: "Keyboard", icon: "keyboard"),
                   Item(title: "Voice", icon: "mic")]),
            ("Agents", [Item(title: "Providers", icon: "person.crop.circle", enabled: live), Item(title: "Threads", icon: "text.bubble", enabled: live),
                        Item(title: "Scheduled tasks", icon: "clock")]),
            ("Code", [Item(title: "Projects", icon: "folder", value: store.shell?.projects.first { $0.id == MSFilter.shared.projectId }?.name),
                      Item(title: "Source control & issues", icon: "arrow.triangle.branch", enabled: live),
                      Item(title: "Worktrees", icon: "square.on.square", enabled: live)]),
            (nil, [Item(title: "Maintenance", icon: "arrow.clockwise", enabled: live), Item(title: "Labs", icon: "flask"),
                   Item(title: "About", icon: "info.circle"), Item(title: "Archive", icon: "archivebox")]),
        ]
    }

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        let shown = groups.map { ($0.0, $0.1.filter { q.isEmpty || $0.title.localizedCaseInsensitiveContains(q) }) }.filter { !$0.1.isEmpty }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if shown.isEmpty {
                    VStack(spacing: 6) {
                        Text("No results").font(.system(size: 18, weight: .semibold))
                        Text("No settings match “\(q)”.").font(MSType.footnote).foregroundStyle(T3M.muted)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 48)
                }
                ForEach(Array(shown.enumerated()), id: \.offset) { _, g in
                    MSSection(g.0) {
                        ForEach(g.1) { item in MSIndexRow(item: item) }
                    }
                }
            }
            .padding(.horizontal, 17.5).padding(.top, 14).padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
        .background(T3M.screen.ignoresSafeArea())
    }
}

/// Une ligne de la liste : icône, libellé, valeur, chevron. Hauteur fixe, Equatable pour sauter les re-rendus.
struct MSIndexRow: View, Equatable {
    let item: MSIndexList.Item
    var body: some View {
        MobileScreensDetailLink(value: item.title) { // [ios-screens] iPad : page ouverte dans le détail
            HStack(spacing: 10.5) {
                Image(systemName: item.icon).font(.system(size: 17)).frame(width: 21, height: 21)
                Text(item.title).font(MSType.body)
                Spacer(minLength: 8)
                if let v = item.value { Text(v).font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(1) }
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .foregroundStyle(T3M.fg)
            .padding(.horizontal, 14)
            .frame(height: 49)
            .opacity(item.enabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .disabled(!item.enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([item.title, item.value].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
    }
}
