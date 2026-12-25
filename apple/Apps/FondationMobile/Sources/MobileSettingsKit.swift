import SwiftUI
import FondationKit

// Briques des réglages iOS, copiées des composants de l'app iOS :
// ListSection.tsx, ListRowLayout.tsx, ListChoiceRow.tsx, ListToggleRow.tsx, SettingsRow.tsx.
// Mesures : typography.ts (body 16/23, footnote 14/19, label 13/17), designTokens.ts (carte 24 pt),
// pages en ScrollView "gap-3 px-5 pt-4". Pas de List : chaque ligne a une structure fixe, donc pas
// d'auto-dimensionnement de cellules UICollectionView au défilement (coût vu au profil, ios/perf.md).

enum MSType {
    static let body = TextFont(16)
    static let bodyLineSpacing: CGFloat = 23 - 19.1
    static let footnote = TextFont(14)
    static let footnoteMedium = TextFont(14, weight: .medium)
    static let label = TextFont(13)
    static let caption = TextFont(12)
    static let headline = TextFont(18)
}

/// Mesures des groupes de lignes, sur le modèle des listes groupées d'iOS : marges 16 pt, lignes de
/// 44 pt au moins, traits insérés depuis le texte et arrêtés à 16 pt du bord droit. Toutes les cartes
/// sont concentriques : rayon extérieur = rayon de l'élément intérieur + marge. Référence : l'icône
/// d'app de 30 pt (coins de 8 pt) posée à 11 pt du bord d'une ligne de 52 pt, d'où 8 + 11 = 19.
/// Un élément posé dans une carte (champ, aperçu) garde 11 pt de marge et 8 pt de rayon.
struct MSMetrics: Equatable, Sendable {
    var hPad: CGFloat
    var vPad: CGFloat
    var minRow: CGFloat
    var minRowDescribed: CGFloat
    var radius: CGFloat
    /// Marge des en-têtes, pieds et notes, alignés sur le texte des lignes.
    var textInset: CGFloat
    var footerInset: CGFloat
    var separatorTrailing: CGFloat

    static let appIcon: CGFloat = 30
    static let appIconRadius: CGFloat = 8
    static let iconRow: CGFloat = 52
    static let iconGap: CGFloat = 14
    /// Élément intérieur d'une carte (champ de saisie, aperçu) : rayon et marge jusqu'au bord de la carte.
    static let innerRadius: CGFloat = appIconRadius
    static let innerPad: CGFloat = (iconRow - appIcon) / 2
    /// Icône de ligne (symbole SF) : cadre et écart avec le libellé.
    static let rowIcon: CGFloat = 21
    static let rowIconGap: CGFloat = 10.5
    /// Début du texte d'une ligne à icône d'app (trait inséré à cet endroit).
    var appIconTextInset: CGFloat { hPad + Self.appIcon + Self.iconGap }
    /// Début du texte d'une ligne à symbole.
    var rowIconTextInset: CGFloat { hPad + Self.rowIcon + Self.rowIconGap }

    /// Valeurs communes Mac / iOS : `FMetrics` (FondationUI). Le rayon reste concentrique avec l'icône
    /// d'app (innerRadius + innerPad = 19 = FMetrics.cornerRadius sur iOS).
    static let hig = MSMetrics(hPad: FMetrics.hPadding, vPad: FMetrics.rowVPadding, minRow: FMetrics.rowMinHeight, minRowDescribed: 58,
                               radius: FMetrics.cornerRadius,
                               textInset: FMetrics.hPadding, footerInset: FMetrics.hPadding, separatorTrailing: FMetrics.hPadding)
}

extension EnvironmentValues {
    @Entry var msMetrics: MSMetrics = .hig
    /// Fill of the `MSSection` cards; nil keeps the app's grouped card. The bot pages set the solid
    /// card of the data visual language (MobileBotSurface.swift).
    @Entry var msCardFill: Color? = nil
    /// Background of an `MSPage`; nil keeps the app's screen colour.
    @Entry var msPageFill: Color? = nil
}

extension View {
    /// Fond d'un élément posé dans une carte de réglages (champ, aperçu), concentrique avec elle.
    func msInnerField(_ fill: Color = MStyle.card) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: MSMetrics.innerRadius, style: .continuous))
    }

    /// Carte seule (hors MSSection) : fond groupé et rayon concentrique des réglages.
    func msCard(_ fill: Color = MStyle.groupedCard) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
    }
}

/// Page de réglages : défilement vertical, marges 16 pt (listes groupées iOS), espacement de sections réglable.
struct MSPage<Content: View>: View {
    var spacing: CGFloat = 10.5
    @ViewBuilder var content: Content
    @Environment(\.msPageFill) private var pageFill
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) { content }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .msPageInfo()
        .scrollIndicators(.hidden)
        .background((pageFill ?? MStyle.screen).ignoresSafeArea())
        .tint(MStyle.primary)
        .foregroundStyle(MStyle.fg)
    }
}

/// The info button of a page, at the top right (#14): it holds the explanations of the page's rows and sections.
/// Put it on the page's scroll view, before any `.sheet`: a sheet has no info button and must keep its texts inline.
private struct MSPageInfo: ViewModifier {
    @State private var notes: [PageInfoNote] = []

    func body(content: Content) -> some View {
        content
            .environment(\.pageInfoHosted, true)
            .onPreferenceChange(PageInfoNotesKey.self) { n in if n != notes { notes = n } }
            .toolbar {
                if !notes.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        PageInfoButton(pageTitle: NSLocalizedString("About this page", comment: ""), notes: notes)
                    }
                    .withoutGlass()
                }
            }
            // The notes are handed to this page only: a page that holds another page does not show them twice.
            .transformPreference(PageInfoNotesKey.self) { $0 = [] }
    }
}

extension View {
    func msPageInfo() -> some View { modifier(MSPageInfo()) }
}

/// Ancien nom gardé pour les vues d'autres zones qui l'emploient encore.
typealias MSList<Content: View> = MSPage<Content>

/// En-tête de groupe, style `FSectionHeader` : casse normale, secondaire, 15 pt.
struct MSHeader: View {
    let text: String
    @Environment(\.msMetrics) private var m
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(loc: text).textFont(FSectionHeader.titleFont).foregroundStyle(.secondary)
            .padding(.horizontal, m.textInset)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Texte d'aide sous un groupe (px-2 text-sm text-foreground-muted).
struct MSNote: View {
    let text: String
    @Environment(\.msMetrics) private var m
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(loc: text).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
            .lineSpacing(19 - 16.7)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, m.textInset)
    }
}

/// Groupe de réglages : titre (optionnel, style `FSectionHeader`, avec élément de fin), carte arrondie
/// (`FMetrics.cornerRadius`), pied (optionnel). Même structure que `SSection` sur Mac.
struct MSSection<Content: View, Trailing: View>: View {
    var title: String?
    var titleIcon: String?
    /// Stays under the card: a state, or what a person must know before choosing.
    var footer: String?
    /// Explains the section: behind the page's info button, or under the card where there is none.
    var info: String?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @Environment(\.msMetrics) private var m
    @Environment(\.msCardFill) private var cardFill
    @Environment(\.pageInfoHosted) private var infoHosted

    init(_ title: String? = nil, titleIcon: String? = nil, footer: String? = nil, info: String? = nil,
         @ViewBuilder trailing: () -> Trailing = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title
        self.titleIcon = titleIcon
        self.footer = footer
        self.info = info
        self.trailing = trailing()
        self.content = content()
    }

    /// What shows under the card, and what goes to the page's info button (#14), in the app's
    /// language: a long footer keeps its first sentence here. Without an info button around (a
    /// sheet that is not an MSPage), everything stays here.
    private var texts: (inline: String?, more: String?) {
        let footer = footer.map(PageInfoText.localized), info = info.map(PageInfoText.localized)
        guard infoHosted else {
            let all = [footer, info].compactMap { $0 }.joined(separator: " ")
            return (all.isEmpty ? nil : all, nil)
        }
        let parts: (inline: String?, more: String?) = footer.map { PageInfo.split($0) } ?? (nil, nil)
        let more = [parts.more, info].compactMap { $0 }.joined(separator: "\n\n")
        return (parts.inline, more.isEmpty ? nil : more)
    }

    private var noteTitle: String {
        title.map(PageInfoText.localized) ?? ""
    }

    var body: some View {
        let parts = texts
        VStack(alignment: .leading, spacing: FMetrics.headerSpacing + 1) {
            if let title {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        if let titleIcon { Image(systemName: titleIcon).glyphFont(13, weight: .semibold).foregroundStyle(.secondary) }
                        Text(loc: title).textFont(FSectionHeader.titleFont).foregroundStyle(.secondary).textLines(1)
                    }
                    .padding(.leading, m.textInset)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    trailing
                }
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardFill ?? MStyle.groupedCard)
                .clipShape(RoundedRectangle(cornerRadius: m.radius, style: .continuous))
            if let inline = parts.inline {
                Text(verbatim: inline).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, m.footerInset)
            }
        }
        // Explanations go to the info button at the top right of the page (MSPage).
        .pageInfoSection(noteTitle, parts.more)
    }
}

enum PageInfoText {
    /// A literal in the app's language. A text with "%" is already built: it would read as a format.
    static func localized(_ s: String) -> String { s.contains("%") ? s : NSLocalizedString(s, comment: "") }
}

/// Trait fin entre deux lignes d'une carte, inséré après l'icône ou depuis le texte (marge de la
/// ligne), arrêté avant le bord droit de la carte : il ne touche jamais les bords.
struct MSSeparator: View {
    var inset: CGFloat? = nil
    var icon = false
    @Environment(\.msMetrics) private var m
    var body: some View {
        Rectangle().fill(MStyle.fg.opacity(0.08)).frame(height: 0.5)
            .padding(.leading, inset ?? (icon ? m.rowIconTextInset : m.hPad))
            .padding(.trailing, m.separatorTrailing)
    }
}

extension MSSeparator {
    /// Trait d'une ligne MSRowLayout : après l'icône quand elle en a une.
    static func row(icon: String?) -> MSSeparator { MSSeparator(icon: icon != nil) }
}

/// ListRowLayout : icône 22 pt dans 24, libellé body, description footnote, détail à droite, accessoire.
struct MSRowLayout<Accessory: View>: View {
    var icon: String?
    let label: String
    var description: String?
    var detail: String?
    var disabled = false
    var danger = false
    /// The accessory is a switch or words: under the label at the accessibility text sizes.
    var wideAccessory = false
    @ViewBuilder var accessory: Accessory
    @Environment(\.msMetrics) private var m
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Accessibility text sizes: the value goes under the label, and each keeps the width of the row.
    private var stacked: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        HStack(alignment: .center, spacing: MSMetrics.rowIconGap) {
            if let icon {
                Group {
                    // "asset:<name>": monochrome vector glyph of the catalog (GitHub mark), template.
                    if icon.hasPrefix("asset:") {
                        Image(String(icon.dropFirst(6))).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: icon).glyphFont(17, weight: .regular)
                    }
                }
                .foregroundStyle(danger ? MStyle.danger : MStyle.fg)
                .frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
            }
            // Hauteurs de ligne : body 16/23, footnote 14/19.
            VStack(alignment: .leading, spacing: 4) {
                Text(loc: label).textFont(MSType.body).foregroundStyle(danger ? MStyle.danger : MStyle.fg)
                    .lineSpacing(MSType.bodyLineSpacing).padding(.vertical, 2)
                    .fixedSize(horizontal: false, vertical: true)
                if let description {
                    Text(loc: description).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        .lineSpacing(2.3).padding(.vertical, 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail, stacked {
                    Text(loc: detail).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if wideAccessory, stacked { accessory.padding(.top, 4) }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let detail, !stacked {
                Text(loc: detail).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 140, alignment: .trailing)
            }
            if !(wideAccessory && stacked) { accessory }
        }
        .padding(.horizontal, m.hPad)
        .padding(.vertical, m.vPad)
        .frame(minHeight: description == nil ? m.minRow : m.minRowDescribed)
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
        Image(systemName: "chevron.right").glyphFont(14, weight: .semibold).foregroundStyle(MStyle.chevron)
    }
}

/// ListChoiceRow : choix exclusif avec coche bleue à droite (rôle radio).
struct MSChoice: View {
    let label: String
    /// État court affiché sous le libellé (valeur, disponibilité, avertissement), jamais une explication.
    var description: String? = nil
    /// Explanation: read by VoiceOver, and behind the page's info button.
    var hint: String? = nil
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
                            Image(systemName: "checkmark").glyphFont(17, weight: .semibold).foregroundStyle(MStyle.primary)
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
            .accessibilityLabel([label, description].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(hint ?? "")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        }
        .pageInfoNote(PageInfoText.localized(label), hint.map(PageInfoText.localized))
    }
}

/// Groupe de choix (chaque ligne après la première porte un trait de séparation). Le troisième champ
/// d'une option est une explication : lue par VoiceOver et derrière le bouton (i) de la page, pas
/// affichée sous le libellé.
struct MSChoiceGroup<ID: Hashable>: View {
    let options: [(ID, String, String?)]
    let selection: ID?
    var disabled = false
    let onSelect: (ID) -> Void
    var body: some View {
        ForEach(Array(options.enumerated()), id: \.offset) { i, o in
            MSChoice(label: o.1, hint: o.2, selected: selection == o.0, separated: i > 0, disabled: disabled) { onSelect(o.0) }
        }
    }
}

/// ListToggleRow / SettingsSwitchRow : `Toggle` natif `.switch`, teinte = accent du thème (comme `SSwitch`).
struct MSSwitch: View {
    var icon: String? = nil
    let label: String
    /// État court sous le libellé (réglage géré, permission refusée…), jamais une explication.
    var subtitle: String? = nil
    /// Explanation: read by VoiceOver, and behind the page's info button.
    var hint: String? = nil
    @Binding var isOn: Bool
    var separated = false
    var disabled = false

    init(icon: String? = nil, label: String, subtitle: String? = nil, hint: String? = nil, isOn: Binding<Bool>, separated: Bool = false, disabled: Bool = false) {
        self.icon = icon
        self.label = label
        self.subtitle = subtitle
        self.hint = hint
        self._isOn = isOn
        self.separated = separated
        self.disabled = disabled
    }

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator.row(icon: icon) }
            MSRowLayout(icon: icon, label: label, description: subtitle, disabled: disabled, wideAccessory: true) {
                Toggle(label, isOn: $isOn)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(MStyle.primary)
                    .disabled(disabled)
                    .accessibilityLabel(label)
                    .accessibilityValue(subtitle ?? "")
                    .accessibilityHint(hint ?? "")
            }
        }
        .pageInfoNote(PageInfoText.localized(label), hint.map(PageInfoText.localized))
    }
}

/// The hint of an action or link row: a sentence that explains goes behind the info button, a few
/// words that only repeat the label stay with VoiceOver.
enum MSRowHint {
    static func note(_ hint: String?) -> String? {
        guard let hint, hint.count > 45 else { return nil }
        return PageInfoText.localized(hint)
    }
}

/// SettingsRow : ligne qui pousse une page, valeur à droite et chevron.
struct MSLinkRow<Destination: View>: View {
    var icon: String? = nil
    let label: String
    var value: String? = nil
    var description: String? = nil
    var hint: String? = nil
    var separated = false
    var disabled = false
    @ViewBuilder var destination: Destination

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator.row(icon: icon) }
            NavigationLink { destination.modifier(MobileHidesDock()) } label: {
                MSRowLayout(icon: icon, label: label, description: description, detail: value, disabled: disabled) { MSChevron() }
                    .contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
            .disabled(disabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([label, value ?? description].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(hint ?? "")
            .accessibilityAddTraits(.isButton)
        }
        .pageInfoNote(PageInfoText.localized(label), MSRowHint.note(hint))
    }
}

/// Ligne bouton (SettingsRow avec onPress, SettingsActionRow).
struct MSActionRow: View {
    var icon: String? = nil
    let label: String
    var description: String? = nil
    var hint: String? = nil
    var value: String? = nil
    var separated = false
    var disabled = false
    var danger = false
    var chevron = true
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator.row(icon: icon) }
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
            .accessibilityHint(hint ?? "")
            .accessibilityAddTraits(.isButton)
        }
        .pageInfoNote(PageInfoText.localized(label), MSRowHint.note(hint))
    }
}

/// Bouton texte bleu (Button tone="text").
struct MSTextButton: View {
    let label: String
    var disabled = false
    var fullWidth = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(loc: label).textFont(16, weight: .medium).foregroundStyle(MStyle.primary)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 48)
                .padding(.horizontal, 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }
}

/// Retour visuel d'appui des RowPressable (fond bg-subtle-strong).
struct MSPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.primary.opacity(0.08) : Color.clear)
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
    @State private var prefs = MSServerPrefs()

    /// Un projet archivé se lit « <projet> · Archived ».
    private func projectTitle(_ p: Project) -> String {
        prefs.values["project.\(p.id).archived"] == true ? "\(p.name) · Archived" : p.name
    }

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
                    MSMenuCheck(title: projectTitle(p), on: filter.projectId == p.id) { filter.projectId = p.id }
                }
            } label: { Text(projects.first { $0.id == filter.projectId }.map(projectTitle) ?? "All projects") }
        } label: {
            Image(systemName: filter.projectId == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(MStyle.fg)
        }
        .accessibilityLabel("Filter settings environments and projects")
        .task(id: projects.map(\.id)) {
            await prefs.load(store, bools: Dictionary(projects.map { ("project.\($0.id).archived", false) }, uniquingKeysWith: { a, _ in a }))
        }
    }
}

/// Entrée de menu avec coche (state "on" des menus natifs).
struct MSMenuCheck: View {
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            if on { Label { Text(loc: title) } icon: { Image(systemName: "checkmark") } } else { Text(loc: title) }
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
    /// Clés modifiées pendant une lecture : la réponse du serveur ne doit pas écraser le choix de l'utilisateur.
    private var touched: Set<String> = []

    // Cache local (par machine) : la valeur connue s'affiche tout de suite, et une écriture
    // qui n'a pas pu partir (tunnel coupé) est rejouée à la prochaine lecture.
    private static let cacheKey = "fondation.mobile.settingsCache"
    private static let pendingKey = "fondation.mobile.settingsPending"
    private func scope(_ store: FondationStoreViewModel) -> String { store.baseURL.absoluteString }
    private func cache(_ store: FondationStoreViewModel) -> [String: Data] {
        (UserDefaults.standard.dictionary(forKey: Self.cacheKey + "." + scope(store)) as? [String: Data]) ?? [:]
    }
    private func setCache(_ store: FondationStoreViewModel, _ key: String, _ data: Data?) {
        var c = cache(store); c[key] = data
        UserDefaults.standard.set(c, forKey: Self.cacheKey + "." + scope(store))
    }
    private func pending(_ store: FondationStoreViewModel) -> [String: Data] {
        (UserDefaults.standard.dictionary(forKey: Self.pendingKey + "." + scope(store)) as? [String: Data]) ?? [:]
    }
    private func setPending(_ store: FondationStoreViewModel, _ key: String, _ data: Data?) {
        var c = pending(store); c[key] = data
        UserDefaults.standard.set(c, forKey: Self.pendingKey + "." + scope(store))
    }

    func load(_ store: FondationStoreViewModel, bools: [String: Bool], strings defaults: [String: String] = [:]) async {
        guard !loaded else { return }
        touched = []
        // 1. Valeur connue (cache) ou défaut, affichée sans attendre le réseau.
        let cached = cache(store)
        for (k, d) in bools where values[k] == nil {
            values[k] = cached[k].flatMap { try? JSONDecoder().decode(Bool.self, from: $0) } ?? d
        }
        for (k, d) in defaults where strings[k] == nil {
            strings[k] = cached[k].flatMap { try? JSONDecoder().decode(String.self, from: $0) } ?? d
        }
        // 2. Écritures en attente : rejouées avant de relire.
        for (k, data) in pending(store) where await store.putKV("settings.\(k)", json: data) { setPending(store, k, nil) }
        let stillPending = Set(pending(store).keys)
        // 3. Lecture serveur : 2xx = valeur, 404 = défaut, échec réseau = on garde la valeur affichée.
        await withTaskGroup(of: (String, Int, Data).self) { group in
            for k in Array(bools.keys) + Array(defaults.keys) {
                group.addTask { let (c, d) = await store.fetchKVStatus("settings.\(k)"); return (k, c, d) }
            }
            for await (k, code, data) in group {
                guard !touched.contains(k), !stillPending.contains(k) else { continue }
                if let d = bools[k] {
                    if (200..<300).contains(code), let v = try? JSONDecoder().decode(Bool.self, from: data) { values[k] = v; setCache(store, k, data) }
                    else if code == 404 { values[k] = d; setCache(store, k, nil) }
                } else if let d = defaults[k] {
                    if (200..<300).contains(code), let v = try? JSONDecoder().decode(String.self, from: data) { strings[k] = v; setCache(store, k, data) }
                    else if code == 404 { strings[k] = d; setCache(store, k, nil) }
                }
            }
        }
        loaded = true
    }

    private func write(_ store: FondationStoreViewModel, _ key: String, _ data: Data) {
        touched.insert(key)
        setCache(store, key, data)
        setPending(store, key, data)
        Task {
            for attempt in 0..<3 {
                if await store.putKV("settings.\(key)", json: data) {
                    // Une écriture plus récente a pu remplacer celle-ci : ne retirer que la nôtre.
                    if self.pending(store)[key] == data { self.setPending(store, key, nil) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(600 * (attempt + 1)))
            }
            // Toujours en attente : rejouée à la prochaine ouverture de la page (valeur gardée affichée).
        }
    }

    func bool(_ store: FondationStoreViewModel, _ key: String) -> Binding<Bool> {
        Binding(get: { self.values[key] ?? false }, set: { v in
            self.values[key] = v
            self.write(store, key, (try? JSONEncoder().encode(v)) ?? Data())
        })
    }

    func string(_ store: FondationStoreViewModel, _ key: String) -> Binding<String> {
        Binding(get: { self.strings[key] ?? "" }, set: { v in
            self.strings[key] = v
            self.write(store, key, (try? JSONEncoder().encode(v)) ?? Data())
        })
    }

    func set(_ store: FondationStoreViewModel, _ key: String, _ v: String) { string(store, key).wrappedValue = v }
}

// MARK: - Liste Settings (SettingsRouteScreen.tsx, SettingsList)

/// Liste de l'onglet Settings : sections (gap-4 px-5 pt-4), lignes SettingsRow de hauteur fixe 56 pt.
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
            ("Computers", [Item(title: "Fondation Account", icon: "globe", value: MobileAccountPresentation.settingsValue(AccountStore.shared)),
                             Item(title: "Environments", icon: "desktopcomputer", value: store.shell == nil ? "0" : "1"),
                             Item(title: "Notifications", icon: "bell.badge")]),
            (nil, [Item(title: "General", icon: "gearshape"), Item(title: "Appearance", icon: "paintbrush"),
                   Item(title: "Chat rows", icon: "text.alignleft"), Item(title: "Chat", icon: "bubble.left.and.bubble.right"),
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
                        Text("No results").textFont(18, weight: .semibold)
                        Text("No settings match “\(q)”.").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 48)
                }
                ForEach(Array(shown.enumerated()), id: \.offset) { _, g in
                    MSSection(g.0) {
                        ForEach(g.1) { item in MSIndexRow(item: item) }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
        .background(MStyle.screen.ignoresSafeArea())
    }
}

/// Une ligne de la liste : icône, libellé, valeur, chevron. Hauteur fixe, Equatable pour sauter les re-rendus.
struct MSIndexRow: View, Equatable {
    let item: MSIndexList.Item
    var body: some View {
        MobileScreensDetailLink(value: item.title) { // [ios-screens] iPad : page ouverte dans le détail
            HStack(spacing: 10.5) {
                Image(systemName: item.icon).glyphFont(17).frame(width: 21, height: 21)
                Text(item.title).textFont(MSType.body)
                Spacer(minLength: 8)
                // Page qui demande un environnement connecté : reste ouvrable (elle dit pourquoi elle est vide).
                if let v = item.value ?? (item.enabled ? nil : MSOffline.label) { Text(v).textFont(MSType.footnote).foregroundStyle(MStyle.muted).lineLimit(1) }
                Image(systemName: "chevron.right").glyphFont(14, weight: .semibold).foregroundStyle(MStyle.chevron)
            }
            .foregroundStyle(MStyle.fg)
            .padding(.horizontal, MSMetrics.hig.hPad)
            .textRow(height: MSMetrics.iconRow, fixed: true)
            .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([item.title, item.value ?? (item.enabled ? nil : MSOffline.label)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
    }
}
