import AppKit
import AVFoundation
import FondationKit
import Observation
import Speech
import SwiftUI

// Contrôles du composer, calqués sur T3 Code (mode sombre).
// Vues pures : tout l'état passe par Binding ou closures. Le câblage se fait dans FondationMacApp.swift.

// MARK: - Briques visuelles communes

/// Libellé de contrôle du composer T3 : icône optionnelle, texte gris, chevron discret.
struct ComposerControlLabel: View {
    @Environment(\.colorScheme) private var scheme
    var icon: String?
    var tint: Color?
    let text: String
    var showsChevron = true
    @State private var hover = false

    var body: some View {
        HStack(spacing: 5) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint ?? T3.textMuted(scheme))
            }
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(hover ? T3.text(scheme) : T3.textMuted(scheme))
                .lineLimit(1)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(T3.textDim(scheme))
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 26)
        .background(hover ? T3.pill(scheme) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

/// Panneau de menu T3 : fond sombre, coins arrondis, bord fin.
struct ComposerMenuPanel<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var width: CGFloat = 260
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(4)
            .frame(width: width, alignment: .leading)
            .background(scheme == .dark ? T3.hex(0x141414) : T3.hex(0xFFFFFF))
    }
}

/// Titre de section de menu (ex. "Permissions", "Reasoning Opus 5.5").
struct ComposerMenuHeader: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var detail: String?

    var body: some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(T3.textDim(scheme))
            if let detail { Text(detail).foregroundStyle(T3.textMuted(scheme)) }
        }
        .font(.system(size: 11.5, weight: .medium))
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 3)
    }
}

struct ComposerMenuDivider: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Rectangle().fill(T3.divider(scheme)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 4)
    }
}

/// Ligne de menu T3 : titre, sous-titre, coche ou raccourci à droite, surlignage au survol.
struct ComposerMenuRow: View {
    @Environment(\.colorScheme) private var scheme
    var icon: String?
    let title: String
    var subtitle: String?
    var badge: String?
    var shortcut: String?
    var checked = false
    var trailingChevron = false
    var enabled = true
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: subtitle == nil ? .center : .top, spacing: 8) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 12))
                        .foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 16)
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13))
                            .foregroundStyle(enabled ? T3.text(scheme) : T3.textDim(scheme))
                        if let badge {
                            Text(badge)
                                .font(.system(size: 11))
                                .foregroundStyle(T3.textDim(scheme))
                        }
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(T3.textMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(T3.textDim(scheme))
                }
                if checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(T3.text(scheme))
                }
                if trailingChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(T3.textDim(scheme))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, subtitle == nil ? 5 : 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hover && enabled ? T3.selectedRow(scheme) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hover = $0 }
    }
}

/// Libellé de la ligne sous le composer (Current checkout, branche, permissions) : 12 px gris, icône 12.
struct ComposerFooterLabel: View {
    @Environment(\.colorScheme) private var scheme
    let icon: T3IconName
    let text: String
    var active = false
    @State private var hover = false

    var body: some View {
        HStack(spacing: 6) {
            T3Icon(name: icon, size: 12, color: T3.fgMuted(scheme))
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(T3.fgMuted(scheme))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(hover || active ? T3.fg(scheme).opacity(0.06) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

// MARK: - 1. Sélecteur de modèle

struct ModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let provider: String
    /// T3 `fastMode` / `serviceTier` "Fast" : le pied du menu montre Standard / Fast seulement si vrai.
    var supportsFast: Bool = false
    /// T3 `agent` (OpenCode) : ligne "Agent" du menu, premier choix par défaut.
    var agents: [String] = []
    /// Compte qui sert le modèle (T3 provider instance) : nom du groupe et marque (couleur, badge, typo).
    var group: String = ""
    var appearance = ProviderAppearance()
    /// Efforts du modèle (manifeste T3 côté démon) ; vide = liste inconnue, tous les niveaux.
    var efforts: [String] = []
    /// Effort de départ du modèle (Opus 5.5 : Medium, Sonnet 5.5 : High).
    var defaultEffort: String? = nil
    /// Fournisseur amont d'un modèle d'agent (OpenCode `azure/...` : « Azure ») et id complet chez
    /// l'agent : le nom court reste lisible, l'id complet sert d'infobulle et de sélection.
    var upstream: String? = nil
    var modelId: String = ""

    /// Groupe du rail : un par compte (« Claude », « Claude Augura »...).
    var groupName: String { group.isEmpty ? provider : group }

    /// Niveaux proposés dans la colonne "Reasoning" : ceux du modèle, sinon les cinq de T3.
    var effortChoices: [ReasoningEffort] {
        let own = efforts.compactMap(ReasoningEffort.init(rawValue:))
        return own.isEmpty ? ReasoningEffort.allCases : own
    }

    /// Effort à garder en passant sur ce modèle : le courant s'il existe, sinon le défaut du modèle,
    /// sinon le niveau inférieur le plus proche (même règle que le démon).
    func effortKeeping(_ current: String) -> String {
        let choices = effortChoices.map(\.rawValue)
        if choices.contains(current) { return current }
        if let d = defaultEffort, choices.contains(d) { return d }
        let order = ReasoningEffort.allCases.map(\.rawValue)
        let rank = order.firstIndex(of: current) ?? 1
        return order[..<rank].reversed().first(where: choices.contains) ?? choices.first ?? current
    }

    private static func claude(_ id: String, _ label: String) -> ModelOption {
        ModelOption(id: id, label: label, provider: "Claude",
                    supportsFast: TurnModelOptionsPayload.claudeModelSupportsFastMode(id))
    }

    /// Les 4 modèles Claude courants du manifeste T3 (Fast sur Opus et Fable 5.2). Seulement en secours :
    /// la liste vient du démon (manifeste T3 + CLI installé) dès qu'il répond.
    static let claudeDefaults: [ModelOption] = [
        claude("claude-opus-5-5", "Claude Opus 5.5"),
        claude("claude-sonnet-5-5", "Claude Sonnet 5.5"),
        claude("claude-fable-5-2", "Claude Fable 5.2"),
        claude("claude-haiku-5-5", "Claude Haiku 5.5"),
    ]

    /// FONDATION_EXTRA_MODELS="OpenCode=opencode/build:GPT via OpenCode;..." : modèles simulés (capture de parité).
    static var extraFromEnvironment: [ModelOption] {
        guard let raw = ProcessInfo.processInfo.environment["FONDATION_EXTRA_MODELS"] else { return [] }
        return raw.split(separator: ";").compactMap { entry in
            let pv = entry.split(separator: "=", maxSplits: 1)
            guard pv.count == 2 else { return nil }
            let il = pv[1].split(separator: ":", maxSplits: 1)
            guard il.count == 2 else { return nil }
            let provider = String(pv[0]), id = String(il[0])
            return ModelOption(id: id, label: String(il[1]), provider: provider,
                               supportsFast: provider.lowercased().hasPrefix("claude") && TurnModelOptionsPayload.claudeModelSupportsFastMode(id),
                               agents: provider.lowercased().hasPrefix("opencode") ? ["build", "plan"] : [])
        }
    }

    /// Modèles marqués `badge: "new"` dans le catalogue T3 (badge "New" dans le menu modèle).
    static let newModelIDs: Set<String> = ["claude-fable-5-2"]
    var isNew: Bool { Self.newModelIDs.contains(id) }

    /// Libellé court pour l'en-tête "Reasoning" (T3 affiche "Opus 5.5").
    var shortLabel: String {
        label.hasPrefix("Claude ") ? String(label.dropFirst(7)) : label
    }

    /// Convertit les providers du daemon en options : les 4 Claude d'abord, puis le reste (dédoublonné).
    /// Plusieurs comptes Claude (T3 « Claude accounts ») : chaque compte a son groupe, ses modèles gardent
    /// l'id nu sur le compte principal et une clé `"<instance>|<modèle>"` ailleurs (ComposerSendTarget).
    static func merged(with providers: [ProviderInstanceStatus]) -> [ModelOption] {
        // Ordre choisi dans Settings > Providers : le démon renvoie la liste déjà triée.
        let ordered = providers.filter(\.available)
        let isClaude = { (p: ProviderInstanceStatus) in p.driverKind == "claude" }
        let claudes = ordered.filter(isClaude)
        func group(_ p: ProviderInstanceStatus) -> String { isClaude(p) && p.label == "Claude Code" ? "Claude" : p.label }
        var out: [ModelOption] = []
        var seen = Set<String>()
        func add(_ o: ModelOption) { if seen.insert(o.id).inserted { out.append(o) } }
        // Secours seulement : un compte Claude sans liste du démon (démon ancien) garde les 4 modèles courants.
        if claudes.isEmpty { claudeDefaults.forEach(add) }
        for c in claudes where c.models.isEmpty {
            for d in claudeDefaults {
                add(ModelOption(id: ComposerSendTarget.key(instance: c.instanceId, model: d.id, providers: providers), label: d.label,
                                provider: "Claude", supportsFast: d.supportsFast, group: group(c), appearance: c.appearance))
            }
        }
        for p in ordered {
            for m in p.models {
                add(ModelOption(id: ComposerSendTarget.key(instance: p.instanceId, model: m.id, providers: providers), label: m.label,
                                provider: isClaude(p) ? "Claude" : p.label,
                                supportsFast: m.supportsFastMode ?? false, agents: m.agents ?? [],
                                group: group(p), appearance: p.appearance,
                                efforts: m.efforts ?? [], defaultEffort: m.defaultEffort,
                                upstream: m.upstream, modelId: m.id))
            }
        }
        return out
    }
}

/// Niveaux de raisonnement T3 (ordre et libellés du menu "Reasoning").
enum ReasoningEffort: String, CaseIterable, Identifiable, Sendable {
    case low, medium, high, xhigh, max
    var id: String { rawValue }
    var title: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "Extra High"
        case .max: "Max"
        }
    }
    static let defaultEffort: ReasoningEffort = .medium
}

/// Options T3 envoyées avec le tour (`send_turn.model_options`) : l'effort choisi, et le réglage
/// Thinking (`fu.modelThinking`) seulement pour un modèle Claude ou Cursor, comme le menu.
enum ComposerTurnOptions {
    @MainActor static func thinking(model: String?, store: FondationStoreViewModel) -> Bool? {
        let id = model ?? store.selectedThread?.modelId
        let provider = ModelOption.merged(with: store.providers).first { $0.id == id }?.provider
            ?? (id?.lowercased().hasPrefix("claude") == true ? "Claude" : nil)
        guard TurnModelOptionsPayload.supportsThinking(providerName: provider) else { return nil }
        return UserDefaults.standard.object(forKey: "fu.modelThinking") as? Bool ?? true
    }

    @MainActor private static func option(model: String?, store: FondationStoreViewModel) -> ModelOption? {
        let id = model ?? store.selectedThread?.modelId
        let all = ModelOption.merged(with: store.providers) + ModelOption.extraFromEnvironment
        return all.first { $0.id == id }
    }

    /// T3 `fastMode` : envoyé seulement pour un modèle qui l'a (sinon le menu le cache).
    @MainActor static func fastMode(model: String?, store: FondationStoreViewModel, fast: Bool) -> Bool? {
        option(model: model, store: store)?.supportsFast == true ? fast : nil
    }

    /// T3 `agent` (OpenCode) : agent choisi dans le menu, ou le premier du modèle.
    @MainActor static func agent(model: String?, store: FondationStoreViewModel) -> String? {
        guard let agents = option(model: model, store: store)?.agents, !agents.isEmpty else { return nil }
        let picked = UserDefaults.standard.string(forKey: "fu.opencodeAgent") ?? ""
        return agents.contains(picked) ? picked : agents.first
    }
}

/// Bouton modèle du composer : "Opus 5.5 Medium" et son menu T3 (providers, modèles, raisonnement, options).
/// `effort` contient le rawValue de `ReasoningEffort` ("low", "medium", "high", "xhigh", "max").
/// Les 4 premiers modèles sont visibles, les suivants apparaissent avec "Show more".
struct ModelPickerButton: View {
    @Binding var model: String?
    @Binding var effort: String
    @Binding var fast: Bool
    var models: [ModelOption] = ModelOption.claudeDefaults
    var ultracode: Binding<Bool>?
    var permission: Binding<PermissionMode>?
    var visibleCount = 4
    /// T3 "Choose models" (⇧-clic) ; nil hors brouillon.
    var multi: Binding<[String]>?
    /// Providers installés mais indisponibles : rail grisé, "Set up <provider>".
    var setupProviders: [String] = []
    /// État des providers (connexion requise) pour le message du provider indisponible.
    var providerStatuses: [ProviderInstanceStatus] = []

    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "model"
    /// Settings › Chat › Model picker (Full / Minimal) et Model label in composer (Full / Compact / Icon only).
    @AppStorage(Pref.modelPickerStyle) private var pickerStyle = ModelPickerStyle.full.rawValue
    @AppStorage(Pref.modelChipLabel) private var chipLabel = ModelChipLabelStyle.full.rawValue
    /// Simple mode (PLAN 2.3): minimal picker and a chip without effort. The stored preferences stay as set.
    @UIModeSetting private var uiMode
    private var simple: Bool { uiMode == .simple }

    /// Modèles du daemon plus ceux simulés par FONDATION_EXTRA_MODELS (capture de parité).
    private var allModels: [ModelOption] { models + ModelOption.extraFromEnvironment }

    private var current: ModelOption? {
        allModels.first(where: { $0.id == model }) ?? (model == nil ? allModels.first : nil)
    }

    private var effortValue: ReasoningEffort { ReasoningEffort(rawValue: effort) ?? .defaultEffort }

    private var multiIds: [String] { multi?.wrappedValue ?? [] }

    /// T3 : l'éclair n'apparaît que si le modèle a Fast et qu'il est actif.
    private var fastShown: Bool { fast && current?.supportsFast == true }

    var buttonTitle: String {
        if multiIds.count > 1 { return MultiModelLabel.text(multiIds, models: models) }
        let name = current?.label ?? model ?? "Choose model"
        let tail = fastShown ? ", Fast" : ""
        if let c = current, c.appearance.showsBadge { return "\(name), \(c.groupName), \(effortValue.title)\(tail)" }
        return "\(name), \(effortValue.title)\(tail)"
    }

    var body: some View {
        Button { open.toggle() } label: {
            ModelPickerLabel(provider: current?.provider ?? "Claude", account: current?.groupName ?? "Claude",
                             appearance: current?.appearance ?? ProviderAppearance(),
                             name: multiIds.count > 1 ? MultiModelLabel.text(multiIds, models: models) : (current?.shortLabel ?? model ?? "Choose model"),
                             effort: multiIds.count > 1 || simple ? "" : effortValue.title, active: open, fast: fastShown,
                             style: simple ? .compact : ModelChipLabelStyle(rawValue: chipLabel) ?? .full, effortLevel: effortValue)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(buttonTitle)
        .accessibilityLabel(buttonTitle)
        // T3 : texte sr-only "Fast mode on" à côté de l'éclair quand la vitesse Fast est active.
        .accessibilityValue(fastShown ? "Fast mode on" : "")
        // T3 composer.effort (⌘⇧E) : ouvre le sélecteur de modèle et d'effort.
        .background(Button("") { open.toggle() }.keyboardShortcut("e", modifiers: [.command, .shift]).opacity(0).accessibilityHidden(true))
        .t3Popover(isPresented: $open, id: "model", placement: .aboveTrailing) {
            if simple || pickerStyle == ModelPickerStyle.minimal.rawValue {
                ModelMenuMinimalPanel(model: $model, effort: $effort, fast: $fast, models: allModels,
                                      ultracode: ultracode, current: current, multi: multi,
                                      onClose: { open = false })
            } else {
                ModelMenuPanel(model: $model, effort: $effort, fast: $fast, models: allModels,
                               ultracode: ultracode, permission: permission, visibleCount: visibleCount,
                               current: current, multi: multi,
                               // FONDATION_SETUP_PROVIDERS=Cursor : provider indisponible simulé (capture de parité).
                               setupProviders: setupProviders + (ProcessInfo.processInfo.environment["FONDATION_SETUP_PROVIDERS"]?
                                    .split(separator: ",").map(String.init) ?? []),
                               providerStatuses: providerStatuses,
                               onClose: { open = false })
            }
        }
    }
}

/// Picker de modèle ouvert : clause `when` T3 `modelPickerOpen` et cible de `modelPicker.jump.N`
/// (routés par `ShellKeyRouter`, donc réglables dans Settings › Keybindings). Compté, car SwiftUI peut
/// appeler onAppear avant le onDisappear de l'ancienne présentation.
@MainActor final class ModelPickerJump {
    static let shared = ModelPickerJump()
    private var count = 0
    private var handler: ((Int) -> Void)?

    var isOpen: Bool { count > 0 }

    func retain(_ h: @escaping (Int) -> Void) { handler = h; count += 1 }

    func release() {
        count = max(0, count - 1)
        if count == 0 { handler = nil }
    }

    /// Retourne false si aucun picker n'est ouvert (la touche suit alors son autre liaison).
    func jump(_ n: Int) -> Bool {
        guard let handler, isOpen else { return false }
        handler(n)
        return true
    }
}

/// Menu modèle T3 (554 x 393) : rail des providers, recherche et liste, colonne "Reasoning", barre d'options.
struct ModelMenuPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var model: String?
    @Binding var effort: String
    @Binding var fast: Bool
    let models: [ModelOption]
    var ultracode: Binding<Bool>?
    var permission: Binding<PermissionMode>?
    let visibleCount: Int
    let current: ModelOption?
    var multi: Binding<[String]>? = nil
    var setupProviders: [String] = []
    var providerStatuses: [ProviderInstanceStatus] = []
    let onClose: () -> Void

    @State private var showMore = false
    @State private var query = ""
    @State private var providerFilter: String?
    /// Rail "Favorites" (étoile) sélectionné.
    @State private var showFavorites = false
    @State private var showPermissions = false
    /// Favoris T3 (`setModelFavorites`), ids séparés par des virgules.
    @AppStorage("fu.modelFavorites") private var favoritesRaw = ""
    /// Derniers modèles choisis, partagés avec l'iPhone (KV du démon) : section « Recent » du rail Favorites.
    private let recents = ModelRecents.shared
    /// Options T3 "Thinking" (Claude, Cursor) et "Agent" (OpenCode).
    @AppStorage("fu.modelThinking") private var thinkingOn = true
    @AppStorage("fu.opencodeAgent") private var opencodeAgent = "build"
    @State private var showAgentChoices = false
    @FocusState private var searchFocused: Bool

    private var effortValue: ReasoningEffort { ReasoningEffort(rawValue: effort) ?? .defaultEffort }
    private var line: Color { T3.fg(scheme).opacity(0.056) }
    private var tint: Color { T3.fg(scheme).opacity(0.012) }

    private var providers: [String] {
        var seen: [String] = []
        for m in models where !seen.contains(m.groupName) { seen.append(m.groupName) }
        for p in setupProviders where !seen.contains(p) { seen.append(p) }
        return seen
    }

    /// Ouvre Settings › Providers (T3 : "Provider settings", "Add provider", "Open provider setup").
    private func openProviderSettings() {
        onClose()
        NotificationCenter.default.post(name: .fondationCommand, object: "providerSettings")
    }

    private var selectedProvider: String { providerFilter ?? current?.groupName ?? providers.first ?? "Claude" }

    private var favorites: [String] { favoritesRaw.split(separator: ",").map(String.init) }

    /// Trois derniers modèles choisis encore proposés, hors favoris (comme l'iPhone).
    private var recentModels: [ModelOption] {
        recents.visible(available: models.map(\.id), excluding: favorites)
            .compactMap { id in models.first { $0.id == id } }
    }

    private var favoriteModels: [ModelOption] { favorites.compactMap { id in models.first { $0.id == id } } }

    private func toggleFavorite(_ id: String) {
        var f = favorites
        if let i = f.firstIndex(of: id) { f.remove(at: i) } else { f.append(id) }
        favoritesRaw = f.joined(separator: ",")
    }

    /// Comme T3 (`Br`) : favoris d'abord, puis les autres modèles du provider.
    private var filtered: [ModelOption] {
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            // Nom court, id complet chez l'agent (`claude-sonnet-4-5`) et fournisseur amont.
            return models.filter { m in
                [m.label, m.modelId, m.upstream ?? ""].contains { $0.localizedCaseInsensitiveContains(q) }
            }
        }
        let fav = favorites
        if showFavorites { return favoriteModels + recentModels }
        let base = models.filter { $0.groupName == selectedProvider }
        return base.filter { fav.contains($0.id) } + base.filter { !fav.contains($0.id) }
    }

    /// Lignes visibles dans l'ordre affiché (T3 `jumpLabel` : ⌘1 à ⌘9 sur les 9 premières).
    private var visibleRows: [ModelOption] {
        let all = filtered
        if !showFavorites && query.isEmpty && setupProviders.contains(selectedProvider) { return [] }
        if query.isEmpty && !showFavorites && !showMore { return Array(all.prefix(visibleCount)) }
        return all
    }

    /// ⌘1 à ⌘9 des lignes visibles, calculés une fois par rendu : chaque ligne relisait `visibleRows`
    /// (filtre de tous les modèles), soit un rendu en O(n²) à chaque survol.
    private var jumpIndex: [String: Int] {
        var out: [String: Int] = [:]
        for (i, m) in visibleRows.prefix(9).enumerated() where out[m.id] == nil { out[m.id] = i }
        return out
    }

    /// T3 modelPicker.jump.N (⌘N, picker ouvert) : choisit la N-ième ligne visible.
    private func jump(_ n: Int) {
        let rows = visibleRows
        guard n >= 1, n <= rows.count else { return }
        multi?.wrappedValue = []
        model = rows[n - 1].id
        effort = rows[n - 1].effortKeeping(effort)
        recents.record(rows[n - 1].id)
        onClose()
    }

    /// ⌘⇧↑ / ⌘⇧↓ (modelPicker.previousProvider / nextProvider) : entrée précédente ou suivante du rail.
    private func stepProvider(_ dir: Int) {
        let entries = [nil] + providers.map { Optional($0) }
        let cur: String? = showFavorites ? nil : selectedProvider
        let i = entries.firstIndex(of: cur) ?? 0
        let next = entries[(i + dir + entries.count) % entries.count]
        showMore = false
        if let next { showFavorites = false; providerFilter = next } else { showFavorites = true }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                rail
                modelColumn
                reasoningColumn
            }
            .frame(height: 346)
            footer
        }
        .frame(width: 552)
        .padding(1)
        .t3PopoverChrome()
        .onAppear { searchFocused = true }
        .background {
            Button("Previous provider") { stepProvider(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .shift]).opacity(0).accessibilityHidden(true)
            Button("Next provider") { stepProvider(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .shift]).opacity(0).accessibilityHidden(true)
        }
        // ⌘1 à ⌘9 (modelPicker.jump.N) : routés par ShellKeyRouter tant que le picker est ouvert.
        .onAppear { ModelPickerJump.shared.retain { n in jump(n) } }
        .task { await recents.refresh() }
        .onDisappear { ModelPickerJump.shared.release() }
    }

    // Rail des providers : favoris, puis un logo par provider ; barre bleue sur le provider affiché.
    private var rail: some View {
        VStack(spacing: 4) {
            railItem(selected: showFavorites, label: "Favorites") {
                T3Icon(name: .star, size: 17, color: showFavorites ? T3.hex(0xE5A50A) : T3.fgMuted(scheme), filled: true)
            } action: { showFavorites = true; showMore = false }
            Rectangle().fill(line).frame(width: 24, height: 1).padding(.vertical, 2)
            // Défile quand les providers dépassent la hauteur du rail : sinon le VStack déborde
            // et les boutons + / réglages tombent sur le pied (segment Standard / Fast).
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(providers, id: \.self) { p in
                        railItem(selected: !showFavorites && p == selectedProvider, label: p) {
                            let first = models.first { $0.groupName == p }
                            ProviderAccountMark(name: p, appearance: first?.appearance ?? ProviderAppearance(), badgeSize: 12) {
                                ProviderLogo(provider: first?.provider ?? p, size: 20)
                            }
                            .opacity(setupProviders.contains(p) ? 0.45 : 1)
                        } action: { showFavorites = false; providerFilter = p; showMore = false }
                        .accessibilityLabel(setupProviders.contains(p) ? "\(p): Not ready." : p)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: .infinity, alignment: .top)
            railItem(selected: false, label: "Add provider") {
                T3Icon(name: .plus, size: 16, color: T3.fgMuted(scheme))
            } action: { openProviderSettings() }
            railItem(selected: false, label: "Provider settings") {
                T3Icon(name: .settings, size: 16, color: T3.fgMuted(scheme))
            } action: { openProviderSettings() }
                .padding(.bottom, 6)
        }
        // Premier icône centré sur la ligne de recherche (haut 9 + 26 / 2), loin du coin arrondi.
        .padding(.top, 6)
        .frame(width: 44)
        .background(T3.fg(scheme).opacity(0.009))
    }

    private func railItem<C: View>(selected: Bool, label: String, @ViewBuilder icon: () -> C, action: @escaping () -> Void) -> some View {
        RailItemButton(selected: selected, label: label, icon: icon(), action: action)
    }

    private var modelColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                T3Icon(name: .search, size: 16, color: T3.fgMuted(scheme).opacity(0.55))
                TextField("", text: $query, prompt: Text("Search models...").foregroundColor(T3.fgMuted(scheme)))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(T3.fg(scheme))
                    .focused($searchFocused)
            }
            .frame(height: 26)
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(searchFocused ? T3.hex(0x346BF1) : line).frame(height: 1)
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    let all = filtered
                    let primary = query.isEmpty && !showFavorites ? Array(all.prefix(visibleCount)) : all
                    let jumps = jumpIndex
                    let favs = Set(favorites)
                    if !showFavorites && query.isEmpty && setupProviders.contains(selectedProvider) {
                        VStack(alignment: .leading, spacing: 8) {
                            // Compte présent mais sans connexion (T3 "{provider} is unauthenticated").
                            if providerStatuses.first(where: { $0.label == selectedProvider })?.authRequired == "credentials" {
                                Text("\(selectedProvider) is unauthenticated")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(T3.fg(scheme))
                                Text("Sign in to use it here.")
                                    .font(.system(size: 13))
                                    .foregroundStyle(T3.fgMuted(scheme))
                            } else {
                            Text("\(selectedProvider) is not set up on this machine.")
                                .font(.system(size: 13))
                                .foregroundStyle(T3.fgMuted(scheme))
                            }
                            Button { openProviderSettings() } label: {
                                Text("Set up \(selectedProvider)")
                                    .font(.system(size: 13, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(T3.fg(scheme).opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Open provider setup")
                            .accessibilityLabel("Set up \(selectedProvider)")
                        }
                        .padding(8)
                    } else if all.isEmpty {
                        // T3 : la recherche attend encore la liste des modèles (providers pas encore lus).
                        Text(showFavorites && query.isEmpty ? "No favorites yet" : providerStatuses.isEmpty && !query.isEmpty ? "Searching project models..." : "No models found")
                            .font(.system(size: 14))
                            .foregroundStyle(T3.fgMuted(scheme))
                            .frame(maxWidth: .infinity, minHeight: 64)
                    } else if showFavorites && query.isEmpty {
                        // Rail Favorites : favoris, puis « Recent » (récents partagés avec l'iPhone).
                        let favModels = favoriteModels, recent = recentModels
                        if !favModels.isEmpty {
                            sectionHeader("Favorites")
                            ForEach(favModels) { m in modelRow(m, jumps: jumps, favorites: favs) }
                        }
                        if !recent.isEmpty {
                            sectionHeader("Recent")
                            ForEach(recent, id: \.id) { m in modelRow(m, jumps: jumps, favorites: favs) }
                        }
                    } else if !showFavorites && query.isEmpty && !favs.isEmpty && all.contains(where: { favs.contains($0.id) }) {
                        sectionHeader("Favorites")
                    }
                    if !(showFavorites && query.isEmpty) {
                        // Vue provider : « Favorites » couvre seulement les favoris, le reste sous le nom du provider.
                        let splitFavorites = !showFavorites && query.isEmpty && primary.first.map { favs.contains($0.id) } == true
                        // Agents qui routent vers plusieurs fournisseurs (OpenCode : Azure, OpenRouter) : un
                        // en-tête par fournisseur amont, dans l'ordre de l'agent.
                        let byUpstream = !showFavorites && query.isEmpty && Set(all.compactMap(\.upstream)).count > 1
                        ForEach(Array(primary.enumerated()), id: \.element.id) { i, m in
                            if splitFavorites && i > 0 && !favs.contains(m.id) && favs.contains(primary[i - 1].id) {
                                sectionHeader(selectedProvider).padding(.top, 4)
                            }
                            if byUpstream, !favs.contains(m.id), let u = m.upstream,
                               i == 0 || primary[i - 1].upstream != u || favs.contains(primary[i - 1].id) {
                                sectionHeader(u).padding(.top, i == 0 ? 0 : 4)
                            }
                            modelRow(m, jumps: jumps, favorites: favs, showsUpstream: !byUpstream)
                        }
                    }
                    if query.isEmpty && !showFavorites && all.count > visibleCount {
                        if showMore {
                            ForEach(Array(all.dropFirst(visibleCount))) { m in modelRow(m, jumps: jumps, favorites: favs, showsUpstream: true) }
                        }
                        Button { showMore.toggle() } label: {
                            Text(showMore ? "Show less" : "Show more")
                                .font(.system(size: 14))
                                .foregroundStyle(T3.fgMuted(scheme))
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 315, alignment: .leading)
        .background(tint)
        .overlay(alignment: .leading) { Rectangle().fill(line).frame(width: 1) }
    }

    private func sectionHeader(_ t: String) -> some View {
        Text(t)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(T3.fgMuted(scheme))
            .padding(.horizontal, 8)
            .frame(height: 24, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func modelRow(_ m: ModelOption, jumps: [String: Int], favorites: Set<String>, showsUpstream: Bool = true) -> some View {
        let picks = multi?.wrappedValue ?? []
        let isFavorite = favorites.contains(m.id)
        let selected = picks.count > 1 ? picks.contains(m.id) : m.id == current?.id
        // Survol tenu par la ligne : un survol ne réévalue plus tout le panneau (rail, colonnes, lignes).
        return HoverHost { rowHovered in T3MenuItem(highlighted: selected, highlight: 0.09, radius: 4, height: 32) {
            // T3 : ⇧-clic ajoute ou retire le modèle de la sélection multiple ("Choose models").
            if let multi, (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.shift) {
                var list = multi.wrappedValue
                if list.isEmpty, let c = current?.id { list = [c] }
                if let i = list.firstIndex(of: m.id) { list.remove(at: i) } else { list.append(m.id) }
                if list.count <= 1 {
                    if let only = list.first { model = only }
                    list = []
                }
                multi.wrappedValue = list
                return
            }
            multi?.wrappedValue = []
            model = m.id
            recents.record(m.id)
            // Effort que ce modèle accepte (Sonnet 4.6 n'a pas Extra High, Haiku 4.5 n'a que Thinking).
            effort = m.effortKeeping(effort)
            onClose()
        } label: { hover in
            HStack(spacing: 8) {
                ProviderAccountMark(name: m.groupName, appearance: m.appearance, badgeSize: 10) {
                    ProviderLogo(provider: m.provider, size: 16)
                }
                Text(m.label).font(.system(size: 14)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                    .layoutPriority(1)
                if showsUpstream, let u = m.upstream {
                    Text(u).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme)).lineLimit(1)
                }
                if m.isNew {
                    Text("NEW")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.4)
                        .foregroundStyle(T3.hex(0x346BF1))
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(T3.hex(0x346BF1).opacity(0.14), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                        .help("New model")
                        .accessibilityLabel("New model")
                }
                if selected { T3Icon(name: .check, size: 14, color: T3.fgMuted(scheme)) }
                Spacer(minLength: 4)
                if let i = jumps[m.id] {
                    Text("⌘\(i + 1)")
                        .font(.system(size: 11))
                        .foregroundStyle(T3.fgMuted(scheme))
                        .padding(.horizontal, 4)
                        .frame(minWidth: 20, minHeight: 18)
                        .background(T3.fg(scheme).opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .accessibilityLabel("Shortcut Command \(i + 1)")
                }
                Color.clear.frame(width: 24, height: 24)
            }
            .padding(.leading, 8)
        }
        // Id complet chez l'agent (`anthropic/claude-sonnet-4-5-20250929`) quand le nom court le cache.
        .help(!m.modelId.isEmpty && m.modelId != m.label ? m.modelId : "")
        // Étoile hors du bouton de ligne (un bouton imbriqué ne recevrait pas le clic).
        .overlay(alignment: .trailing) {
            Button { toggleFavorite(m.id) } label: {
                T3Icon(name: .star, size: 13, color: isFavorite ? T3.hex(0xE5A50A) : T3.fgMuted(scheme).opacity(0.8), filled: isFavorite)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isFavorite ? "Remove from favorites" : "Add to favorites")
            .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
            .opacity(isFavorite || rowHovered ? 1 : 0.001)
        }
        }
    }

    /// Options T3 du provider sous l'effort (descripteurs `thinking` booléen et `agent`, AddProviderInstanceDialog) :
    /// Claude et Cursor ont "Thinking" On/Off, OpenCode a "Agent" Build/Plan.
    @ViewBuilder private var modelOptions: some View {
        let p = (current?.provider ?? "").lowercased()
        let thinking = p == "claude" || p.hasPrefix("cursor")
        // T3 : la ligne "Agent" suit le descripteur `agent` du modèle (OpenCode : build, plan).
        let agents = current?.agents ?? []
        let agent = !agents.isEmpty
        let agentValue = agents.contains(opencodeAgent) ? opencodeAgent : (agents.first ?? "build")
        if thinking || agent {
            VStack(spacing: 2) {
                if thinking {
                    HStack(spacing: 8) {
                        optionLabel("Thinking", nil)
                        Toggle("Thinking", isOn: $thinkingOn)
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .labelsHidden()
                            .accessibilityLabel("Thinking")
                            .accessibilityValue(thinkingOn ? "On" : "Off")
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 34)
                }
                if agent {
                    // T3 QE : ligne libellé/valeur qui ouvre les choix (Build, Plan).
                    Button { showAgentChoices.toggle() } label: {
                        HStack(spacing: 6) {
                            optionLabel("Agent", agentValue.capitalized)
                            T3Icon(name: showAgentChoices ? .chevronDown : .chevronRight, size: 12, color: T3.fgMuted(scheme))
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Agent, \(agentValue.capitalized)")
                    if showAgentChoices {
                        ForEach(agents.map { ($0, $0.capitalized) }, id: \.0) { id, title in
                            T3MenuItem(highlighted: false, highlight: 0.09, radius: 4, height: 32) {
                                opencodeAgent = id
                                showAgentChoices = false
                            } label: { _ in
                                HStack {
                                    Text(title).font(.system(size: 14)).foregroundStyle(T3.fg(scheme))
                                    Spacer()
                                    if agentValue == id { T3Icon(name: .check, size: 14, color: T3.fg(scheme)) }
                                }
                                .padding(.horizontal, 8)
                            }
                            .accessibilityLabel(title)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .overlay(alignment: .top) { Rectangle().fill(line).frame(height: 1).padding(.horizontal, 12) }
            .padding(.top, 4)
        }
    }

    /// Libellé et valeur sur une seule ligne (la valeur, si présente, alignée à droite avant le contrôle).
    private func optionLabel(_ label: String, _ value: String?) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 14)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
            Spacer(minLength: 4)
            if let value {
                Text(value).font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme)).lineLimit(1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var reasoningColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Reasoning").font(.system(size: 14)).foregroundStyle(T3.fgMuted(scheme))
                Spacer()
                Text(current?.shortLabel ?? "").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
            }
            .padding(.top, 4.5)
            .frame(height: 33, alignment: .top)
            .overlay(alignment: .bottom) { Rectangle().fill(line).frame(height: 1) }
            .padding(.horizontal, 12)
            .padding(.top, 9)

            VStack(spacing: 2) {
                ForEach(current?.effortChoices ?? ReasoningEffort.allCases) { e in
                    T3MenuItem(highlighted: false, highlight: 0.09, radius: 4, height: 32) {
                        effort = e.rawValue
                    } label: { _ in
                        HStack {
                            Text(e.title).font(.system(size: 14)).foregroundStyle(T3.fg(scheme))
                            Spacer()
                            if e == effortValue { T3Icon(name: .check, size: 14, color: T3.fg(scheme)) }
                        }
                        .padding(.horizontal, 8)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 11)
            modelOptions
            Spacer(minLength: 0)
        }
        .frame(width: 192, alignment: .leading)
        .background(tint)
        .overlay(alignment: .leading) { Rectangle().fill(line).frame(width: 1) }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            // T3 `iD` : pas de descripteur fastMode / serviceTier pour ce modèle, pas de segment de vitesse.
            if current?.supportsFast == true {
                T3Segmented {
                    T3Segment(title: "Standard", selected: !fast, position: .first) { fast = false }
                    T3Segment(icon: .zap, title: "Fast", selected: fast, position: .last) { fast = true }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Fast Mode")
            }
            if let ultracode {
                T3Segmented {
                    T3Segment(icon: .ultracode, title: "Ultracode", selected: ultracode.wrappedValue, position: .only) {
                        ultracode.wrappedValue.toggle()
                    }
                }
            }
            Spacer()
            if let permission {
                Button { showPermissions.toggle() } label: {
                    HStack(spacing: 6) {
                        T3Icon(name: permission.wrappedValue.t3Icon, size: 14, color: T3.fgMuted(scheme))
                        Text(permission.wrappedValue.title).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                        T3Icon(name: .chevronUp, size: 12, color: T3.fgMuted(scheme))
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(showPermissions ? T3.fg(scheme).opacity(0.06) : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottomTrailing) {
                    if showPermissions {
                        PermissionsPanel(mode: permission) { showPermissions = false }
                            .fixedSize()
                            .offset(y: -32)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 45)
        .background(tint)
        .overlay(alignment: .top) { Rectangle().fill(line).frame(height: 1) }
    }
}

/// Ligne de menu T3 : surlignage au survol (blanc 6 à 9 %), coins de 4.
struct T3MenuItem<Label: View>: View {
    @Environment(\.colorScheme) private var scheme
    var highlighted = false
    var highlight: Double = 0.08
    var radius: CGFloat = 4
    var height: CGFloat = 28
    let action: () -> Void
    @ViewBuilder let label: (Bool) -> Label
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            label(hover)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .background(highlighted || hover ? T3.fg(scheme).opacity(highlight) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// Survol tenu par la vue elle-même : `content` reçoit l'état, seul ce sous-arbre se réévalue au survol.
struct HoverHost<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var hover = false

    var body: some View {
        content(hover).onHover { hover = $0 }
    }
}

/// Groupe segmenté T3 : fond blanc 4,4 %, rayon 8, marge 2.
struct T3Segmented<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: 0) { content() }
            .padding(2)
            .background(T3.fg(scheme).opacity(0.044))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

enum T3SegmentPosition { case first, middle, last, only }

struct T3Segment: View {
    @Environment(\.colorScheme) private var scheme
    var icon: T3IconName?
    var title: String?
    var iconSize: CGFloat = 12
    var width: CGFloat?
    let selected: Bool
    var position: T3SegmentPosition = .middle
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { T3Icon(name: icon, size: iconSize, color: selected ? T3.fg(scheme) : T3.fgMuted(scheme)) }
                if let title { Text(title).font(.system(size: 12)).foregroundStyle(selected ? T3.fg(scheme) : T3.fgMuted(scheme)) }
            }
            .padding(.horizontal, width == nil ? 8 : 0)
            .frame(width: width, height: 24)
            .background(selected ? T3.fg(scheme).opacity(0.0792) : .clear)
            .clipShape(UnevenRoundedRectangle(
                topLeadingRadius: position == .first || position == .only ? 6 : 0,
                bottomLeadingRadius: position == .first || position == .only ? 6 : 0,
                bottomTrailingRadius: position == .last || position == .only ? 6 : 0,
                topTrailingRadius: position == .last || position == .only ? 6 : 0,
                style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Libellé T3 du bouton modèle : logo du provider, "Opus 5.5" (80 %) puis "Medium" (gris), sans chevron.
struct ModelPickerLabel: View {
    @Environment(\.colorScheme) private var scheme
    let provider: String
    var account: String = ""
    var appearance = ProviderAppearance()
    let name: String
    let effort: String
    var active = false
    var fast = false
    /// Settings › Chat › Model label in composer : Full, Compact (sans effort) ou Icon only.
    var style: ModelChipLabelStyle = .full
    /// Effort pour le point du style Icon only.
    var effortLevel: ReasoningEffort = .defaultEffort
    @State private var hover = false

    var body: some View {
        HStack(spacing: style == .icon ? 4 : 6) {
            // T3 : logo du fournisseur + petit badge arrondi aux initiales du compte, dans sa couleur.
            ProviderAccountMark(name: account.isEmpty ? provider : account, appearance: appearance, badgeSize: 10) {
                ProviderLogo(provider: provider, size: 16)
            }
            .overlay(alignment: .topTrailing) {
                if style == .icon && !effort.isEmpty { ModelEffortDot(effort: effortLevel).offset(x: 2, y: -1) }
            }
            if style != .icon {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(name).font(.system(size: 13.5, weight: .medium)).foregroundStyle(T3.controlFg(scheme))
                    // Effort en libellé secondaire discret, l'éclair seulement en Fast.
                    if !effort.isEmpty && style == .full {
                        Text(effort).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme).opacity(0.85))
                    }
                    if fast { T3Icon(name: .zap, size: 11, color: T3.fgMuted(scheme)) }
                }
                .lineLimit(1)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(T3.fgMuted(scheme).opacity(hover || active ? 1 : 0.6))
        }
        .padding(.leading, 7)
        .padding(.trailing, 8)
        .frame(height: 28)
        .background {
            if hover || active {
                Color.clear.fondationGlass(Capsule(style: .continuous), fallback: T3.fg(scheme).opacity(0.06),
                                           border: T3.fg(scheme).opacity(0.08))
            }
        }
        .clipShape(Capsule(style: .continuous))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

/// Logo du provider tel que T3 l'affiche (Claude : étoile orange #D97757, Codex : logo OpenAI), marques
/// officielles des agents ACP (OpenCode, Gemini, Kiro, Pi), pastille d'initiales sinon. `provider` :
/// nom du groupe, id d'instance ou driver ; une instance renommée retrouve sa marque par le démon.
struct ProviderLogo: View {
    @Environment(\.colorScheme) private var scheme
    let provider: String
    var size: CGFloat = 16
    var body: some View {
        let p = provider.lowercased()
        switch ProviderBrand.resolve(provider) ?? (p.contains("gpt") ? .codex : nil) {
        case .claude?:
            T3Icon(name: .claude, size: size)
        case .codex?:
            T3Icon(name: .openai, size: size, color: T3.fg(scheme))
        case .antigravity?:
            Image("AntigravityMark").resizable().interpolation(.high).scaledToFit().frame(width: size, height: size)
        case let b? where b.hasVectorMark:
            ProviderBrandMark(brand: b, size: size, tint: T3.fg(scheme))
        default:
            ProviderInitialsMark(label: provider, size: size)
        }
    }
}

// MARK: - 2. Permissions

/// Modes d'accès T3. Les rawValue correspondent aux chaînes déjà utilisées par le composer
/// ("supervised", "auto_accept_edits", "auto", "full_access").
enum PermissionMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case supervised
    case autoEdits = "auto_accept_edits"
    case auto
    case fullAccess = "full_access"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .supervised: "Supervised"
        case .autoEdits: "Auto-accept edits"
        case .auto: "Auto"
        case .fullAccess: "Full access"
        }
    }

    var detail: String {
        switch self {
        case .supervised: "Ask before commands and file changes."
        case .autoEdits: "Auto-approve edits, ask before other actions."
        case .auto: "Supported providers approve routine actions; others still ask."
        case .fullAccess: "Allow commands and edits without prompts."
        }
    }

    /// Icône lucide de T3 (lock, pencil-line, shield-check, shield-off).
    var t3Icon: T3IconName {
        switch self {
        case .supervised: .lock
        case .autoEdits: .pencilLine
        case .auto: .shieldCheck
        case .fullAccess: .shieldOff
        }
    }

    var icon: String {
        switch self {
        case .supervised: "lock"
        case .autoEdits: "pencil"
        case .auto: "sparkles"
        case .fullAccess: "lock.open"
        }
    }
}

/// Panneau "Permissions" de T3 : quatre icônes segmentées, puis titre et description du mode choisi.
struct PermissionsPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var mode: PermissionMode
    var onPick: () -> Void = {}
    @State private var hovered: PermissionMode?
    @State private var policy = ManagedPolicyModel.shared

    var body: some View {
        let shown = hovered ?? mode
        VStack(alignment: .leading, spacing: 0) {
            Text("Permissions")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3.fgMuted(scheme))
                .frame(height: 16)
                .padding(.bottom, 6)
            T3Segmented {
                ForEach(Array(PermissionMode.allCases.enumerated()), id: \.element) { i, p in
                    // Politique gérée (T3 managedRuntimeModeDenial) : un mode au-dessus du plafond reste visible, inactif.
                    let denied = policy.runtimeDenial(p.rawValue) != nil
                    T3Segment(icon: p.t3Icon, iconSize: 14, width: 67, selected: p == mode,
                              position: i == 0 ? .first : (i == 3 ? .last : .middle)) {
                        guard !denied else { return }
                        mode = p
                        onPick()
                    }
                    .opacity(denied ? 0.35 : 1)
                    .onHover { hovered = $0 ? p : (hovered == p ? nil : hovered) }
                    .help(p.title)
                    .accessibilityLabel(p.title)
                }
            }
            .padding(.bottom, 6)
            Text(shown.title)
                .font(.system(size: 14))
                .foregroundStyle(T3.fg(scheme))
                .frame(height: 20)
            Text(policy.runtimeDenial(shown.rawValue) ?? shown.detail)
                .font(.system(size: 12))
                .lineSpacing(0)
                .foregroundStyle(T3.fgMuted(scheme))
                .frame(width: 272, height: 32, alignment: .topLeading)
                .padding(.top, 2)
            if let org = policy.organization, policy.ceilingMessage != nil {
                ManagedLockBadge(organization: org).padding(.top, 4)
            }
        }
        .task { await policy.load() }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .padding(4)
        .frame(width: 296, alignment: .leading)
        .padding(1)
        .t3PopoverChrome()
    }
}

/// Bouton "Full access" sous le composer et son panneau "Permissions".
struct PermissionsMenuButton: View {
    @Binding var mode: PermissionMode
    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "permissions"

    // Simple mode (PLAN 2.3): the permission mode stays as set, the control is advanced.
    var body: some View { advancedBody.advancedOnly() }

    @ViewBuilder private var advancedBody: some View {
        Button { open.toggle() } label: {
            ComposerFooterLabel(icon: mode.t3Icon, text: mode.title, active: open)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Permissions: \(mode.title)")
        .t3Popover(isPresented: $open, id: "permissions", placement: .aboveTrailing) {
            PermissionsPanel(mode: $mode) { open = false }
        }
    }
}

// MARK: - 3. Workspace

/// Bouton "Workspace" : "Current checkout" ou "New worktree".
struct WorkspaceMenuButton: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var useWorktree: Bool
    /// T3 : worktree du dernier thread du projet, proposé dans le menu (⌘⇧L le choisit aussi).
    var previous: PreviousWorktreeCandidate? = nil
    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "workspace"
    @State private var choice = PreviousWorktreeChoice.shared

    private var title: String { choice.picked?.label ?? (useWorktree ? "New worktree" : "Current checkout") }

    // Simple mode (PLAN 2.3): workspace or worktree choice is advanced; the stored choice stays active.
    var body: some View { advancedBody.advancedOnly() }

    @ViewBuilder private var advancedBody: some View {
        Button { open.toggle() } label: {
            ComposerFooterLabel(icon: useWorktree ? .folderGit : .folder, text: title, active: open)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Workspace: \(title)")
        .t3Popover(isPresented: $open, id: "workspace", placement: .belowLeading) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Workspace")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3.fgMuted(scheme))
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                workspaceRow(.folder, "Current checkout", selected: !useWorktree && choice.picked == nil) { useWorktree = false; choice.picked = nil }
                workspaceRow(.folderGit, "New worktree", selected: useWorktree && choice.picked == nil) { useWorktree = true; choice.picked = nil }
                if let p = previous {
                    // T3 BranchToolbar.logic : « Previous worktree (branche) », le dossier en bulle.
                    workspaceRow(.folderGit, p.branch.isEmpty ? "Previous worktree" : "Previous worktree (\(p.branch))", selected: choice.picked == p) { useWorktree = false; choice.picked = p }
                        .help(p.label)
                }
            }
            .padding(4)
            .fixedSize()
            .padding(1)
            .t3PopoverChrome()
        }
    }

    private func workspaceRow(_ icon: T3IconName, _ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        T3MenuItem(highlighted: selected, highlight: 0.08, radius: 4, height: 29) {
            action()
            open = false
        } label: { _ in
            HStack(spacing: 6) {
                T3Icon(name: icon, size: 12, color: T3.fgMuted(scheme))
                Text(text).font(.system(size: 14)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
            }
            .padding(.horizontal, 8)
        }
    }
}

// MARK: - 4. Branches

/// Bouton "Branch: main" et son popover : recherche, liste avec "current", création.
struct BranchPickerPopover: View {
    let branches: [String]
    let current: String
    let onSwitch: (String) -> Void
    let onCreate: (String) -> Void

    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            ComposerFooterLabel(icon: .branch, text: current.isEmpty ? "No branch" : current, active: open)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Branch: \(current)")
        .t3Popover(isPresented: $open, id: "branch", placement: .aboveTrailing) {
            BranchPickerList(branches: branches, current: current, onSwitch: { b in
                onSwitch(b); open = false
            }, onCreate: { b in
                onCreate(b); open = false
            })
        }
    }
}

/// Contenu du popover de branches T3 (320 de large) : "Search refs...", liste avec "current", création.
struct BranchPickerList: View {
    @Environment(\.colorScheme) private var scheme
    let branches: [String]
    let current: String
    let onSwitch: (String) -> Void
    let onCreate: (String) -> Void

    @State private var query = ""
    @FocusState private var focused: Bool

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var filtered: [String] {
        let list = trimmed.isEmpty ? branches : branches.filter { $0.localizedCaseInsensitiveContains(trimmed) }
        // Branche courante en tête, comme T3.
        return list.sorted { a, b in
            if a == current { return true }
            if b == current { return false }
            return false
        }
    }

    private var canCreate: Bool {
        !trimmed.isEmpty && !branches.contains(trimmed) && !trimmed.contains(" ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                T3Icon(name: .search, size: 16, color: T3.fgMuted(scheme).opacity(0.55))
                TextField("", text: $query, prompt: Text("Search refs...").foregroundColor(T3.fgMuted(scheme)))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(T3.fg(scheme))
                    .focused($focused)
                    .onSubmit(submit)
            }
            .frame(height: 26)
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(focused ? T3.hex(0x346BF1) : T3.fg(scheme).opacity(0.056)).frame(height: 1)
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(filtered, id: \.self) { b in
                        T3MenuItem(highlighted: b == current, highlight: 0.06, radius: 4, height: 28) {
                            if b != current { onSwitch(b) }
                        } label: { _ in
                            HStack {
                                Text(b).font(.system(size: 14)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                                Spacer(minLength: 6)
                                if b == current {
                                    Text("current").font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme).opacity(0.7))
                                }
                            }
                            .padding(.horizontal, 8)
                        }
                    }
                    if canCreate {
                        T3MenuItem(highlighted: filtered.isEmpty, highlight: 0.06, radius: 4, height: 28) {
                            onCreate(trimmed)
                        } label: { _ in
                            HStack(spacing: 6) {
                                T3Icon(name: .plus, size: 12, color: T3.fgMuted(scheme))
                                Text("Create branch \"\(trimmed)\"").font(.system(size: 14)).foregroundStyle(T3.fg(scheme))
                            }
                            .padding(.horizontal, 8)
                        }
                    }
                    if filtered.isEmpty && !canCreate {
                        Text("No refs found")
                            .font(.system(size: 14))
                            .foregroundStyle(T3.fgMuted(scheme))
                            .padding(8)
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .padding(.vertical, 12)
            }
            .frame(maxHeight: 280)
            .fixedSize(horizontal: false, vertical: true)
            .scrollIndicators(.never)
        }
        .frame(width: 318, alignment: .leading)
        .padding(1)
        .t3PopoverChrome()
        .onAppear { focused = true }
    }

    private func submit() {
        if let exact = branches.first(where: { $0 == trimmed }) {
            if exact != current { onSwitch(exact) }
        } else if canCreate {
            onCreate(trimmed)
        } else if filtered.count == 1, let only = filtered.first, only != current {
            onSwitch(only)
        }
    }
}

// MARK: - 5. Git

/// Bouton scindé T3 : "Commit" + chevron "Git action options" (Commit, Push, Publish repository...).
/// `hasRemote` : si vrai, propose "Push" ; sinon "Publish repository..." (cas T3 observé).
struct GitActionsMenu: View {
    @Environment(\.colorScheme) private var scheme
    let onCommit: () -> Void
    let onPush: () -> Void
    let onPublish: () -> Void
    var hasRemote = false
    var enabled = true

    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "git"

    var body: some View {
        Button { open.toggle() } label: {
            T3Icon(name: .chevronDown, size: 16, color: T3.fgMuted(scheme))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(T3RowButtonStyle())
        .accessibilityLabel("Git action options")
        .help("Git action options")
        .t3Popover(isPresented: $open, id: "gitActions", placement: .belowTrailing) {
            T3MenuList(width: 262) {
                T3MenuListRow(title: "Commit", enabled: enabled) {
                    T3Icon(name: .gitCommit, size: 16, color: T3.fgMuted(scheme))
                } action: { open = false; onCommit() }
                if hasRemote {
                    T3MenuListRow(title: "Push") {
                        T3Icon(name: .cloudUpload, size: 16, color: T3.fgMuted(scheme))
                    } action: { open = false; onPush() }
                }
                T3MenuListRow(title: "Publish repository...") {
                    T3Icon(name: .cloudUpload, size: 16, color: T3.fgMuted(scheme))
                } action: { open = false; onPublish() }
            }
        }
    }
}

/// Feuille de commit : message multiligne, Cancel / Commit / Commit and push.
struct CommitSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Binding var message: String
    let onCommit: () -> Void
    let onCommitAndPush: () -> Void
    var changeSummary: String?

    private var canCommit: Bool { !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Commit changes")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(T3.textStrong(scheme))
            if let changeSummary {
                Text(changeSummary).font(T3.small).foregroundStyle(T3.textMuted(scheme))
            }
            ScriptSheetField(label: "Message") {
                TextEditor(text: $message)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 110)
                    .padding(6)
                    .background(T3.composerBg(scheme))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(T3.composerBorder(scheme), lineWidth: 1))
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Commit and push") {
                    onCommitAndPush(); dismiss()
                }
                .disabled(!canCommit)
                Button("Commit") {
                    onCommit(); dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canCommit)
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(T3.cardBg(scheme))
    }
}

// MARK: - 6. Scripts de projet (dialogue T3 "Add Action")

struct ProjectScript: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var keybinding: String?
    var command: String
    var previewURL: String?
    var runOnWorktreeCreate: Bool = false
}

/// Persistance JSON des scripts dans UserDefaults, une clé par projet.
@MainActor
@Observable
final class ProjectScriptStore {
    let projectId: String
    private(set) var scripts: [ProjectScript] = []
    @ObservationIgnored private let defaults: UserDefaults

    init(projectId: String, defaults: UserDefaults = .standard) {
        self.projectId = projectId
        self.defaults = defaults
        scripts = Self.load(projectId: projectId, defaults: defaults)
    }

    static func key(for projectId: String) -> String { "fondation.projectScripts.\(projectId)" }

    static func load(projectId: String, defaults: UserDefaults = .standard) -> [ProjectScript] {
        guard let data = defaults.data(forKey: key(for: projectId)),
              let list = try? JSONDecoder().decode([ProjectScript].self, from: data) else { return [] }
        return list
    }

    func upsert(_ script: ProjectScript) {
        if let i = scripts.firstIndex(where: { $0.id == script.id }) {
            scripts[i] = script
        } else {
            scripts.append(script)
        }
        save()
    }

    func remove(id: UUID) {
        scripts.removeAll { $0.id == id }
        save()
    }

    func move(fromOffsets: IndexSet, toOffset: Int) {
        scripts.move(fromOffsets: fromOffsets, toOffset: toOffset)
        save()
    }

    /// Scripts à lancer après création d'un worktree.
    var worktreeScripts: [ProjectScript] { scripts.filter(\.runOnWorktreeCreate) }

    private func save() {
        if let data = try? JSONEncoder().encode(scripts) {
            defaults.set(data, forKey: Self.key(for: projectId))
        }
    }
}

/// Champ étiqueté des feuilles T3.
struct ScriptSheetField<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    var hint: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(T3.text(scheme))
                if let hint { Text(hint).font(.system(size: 12)).foregroundStyle(T3.textDim(scheme)) }
            }
            content()
        }
    }
}

/// Capture d'un raccourci clavier : clic, puis appui sur la combinaison. Échap annule, Suppr efface.
struct KeybindingRecorderField: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var keybinding: String?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button { recording ? stop() : start() } label: {
                Text(recording ? "Press shortcut…" : (keybinding ?? "Record shortcut"))
                    .font(.system(size: 13, design: keybinding == nil || recording ? .default : .monospaced))
                    .foregroundStyle(recording ? T3.working : (keybinding == nil ? T3.textDim(scheme) : T3.text(scheme)))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(T3.composerBg(scheme))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(recording ? T3.working : T3.composerBorder(scheme), lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if keybinding != nil && !recording {
                Button { keybinding = nil } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(T3.textDim(scheme))
                }
                .buttonStyle(.plain)
                .help("Clear shortcut")
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = event.charactersIgnoringModifiers ?? ""
            MainActor.assumeIsolated {
                handle(keyCode: code, modifiers: mods, characters: chars)
            }
            return nil
        }
    }

    private func stop() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String) {
        switch keyCode {
        case 53: stop(); return // Échap
        case 51, 117: keybinding = nil; stop(); return // Suppr
        default: break
        }
        // Un raccourci exige au moins une touche modificatrice (hors Maj seule).
        guard !modifiers.intersection([.command, .control, .option]).isEmpty else { return }
        keybinding = Self.format(modifiers: modifiers, keyCode: keyCode, characters: characters)
        stop()
    }

    static func format(modifiers: NSEvent.ModifierFlags, keyCode: UInt16, characters: String) -> String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        let named: [UInt16: String] = [36: "↩", 48: "⇥", 49: "Space", 123: "←", 124: "→", 125: "↓", 126: "↑",
                                       122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
                                       98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"]
        s += named[keyCode] ?? characters.uppercased()
        return s
    }
}

/// Dialogue T3 "Add Action" : Name, Keybinding, Command, Preview URL, exécution auto sur worktree.
struct AddProjectScriptSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    var initial: ProjectScript?
    let onSave: (ProjectScript) -> Void

    @State private var name = ""
    @State private var keybinding: String?
    @State private var command = ""
    @State private var previewURL = ""
    @State private var runOnWorktreeCreate = false
    @State private var didLoad = false

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(initial == nil ? "Add Action" : "Edit Action")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(T3.textStrong(scheme))

            ScriptSheetField(label: "Name") {
                TextField("Dev server", text: $name)
                    .textFieldStyle(.plain)
                    .modifier(ScriptInputChrome())
            }
            ScriptSheetField(label: "Keybinding") {
                KeybindingRecorderField(keybinding: $keybinding)
            }
            ScriptSheetField(label: "Command") {
                TextEditor(text: $command)
                    .font(.system(size: 12.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 90)
                    .padding(4)
                    .background(T3.composerBg(scheme))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.composerBorder(scheme), lineWidth: 1))
            }
            ScriptSheetField(label: "Preview URL", hint: "(optional)") {
                TextField("http://localhost:3000", text: $previewURL)
                    .textFieldStyle(.plain)
                    .modifier(ScriptInputChrome())
            }
            Toggle("Run automatically on worktree creation", isOn: $runOnWorktreeCreate)
                .toggleStyle(.checkbox)
                .font(.system(size: 13))
                .foregroundStyle(T3.text(scheme))

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save action") {
                    let url = previewURL.trimmingCharacters(in: .whitespaces)
                    onSave(ProjectScript(
                        id: initial?.id ?? UUID(),
                        name: name.trimmingCharacters(in: .whitespaces),
                        keybinding: keybinding,
                        command: command,
                        previewURL: url.isEmpty ? nil : url,
                        runOnWorktreeCreate: runOnWorktreeCreate
                    ))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(T3.cardBg(scheme))
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            if let s = initial {
                name = s.name
                keybinding = s.keybinding
                command = s.command
                previewURL = s.previewURL ?? ""
                runOnWorktreeCreate = s.runOnWorktreeCreate
            }
        }
    }
}

private struct ScriptInputChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .font(.system(size: 13))
            .foregroundStyle(T3.text(scheme))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(T3.composerBg(scheme))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.composerBorder(scheme), lineWidth: 1))
    }
}

// MARK: - 7. Dictée

/// Réglages de dictée du Mac : clés partagées FondationSpeech (`dictation.*`), avec repli sur les
/// préférences existantes de la page Voice (`pref.voice.*`, aussi écrites par le miroir des réglages T3).
enum MacDictation {
    static func settings(projectId: String? = nil) -> DictationSettings {
        let d = UserDefaults.standard
        var s = DictationSettings.load(d)
        switch d.string(forKey: Pref.transcriber) {
        case "whisper": s.engine = .local
        case "cloud": s.engine = .cloud
        default: s.engine = .apple
        }
        s.language = language(d.string(forKey: VoicePrefs.language) ?? "auto")
        let dictionary = PrefJSON.decode(d.string(forKey: Pref.voiceDictionary) ?? "", as: [String].self) ?? []
        // Dictionnaires : le sien, celui de l'environnement et celui du projet (Settings > Voice).
        s.vocabulary = DictationPrefs.parseVocabulary((dictionary + VoiceW3.extraVocabulary(projectId: projectId) + s.vocabulary).joined(separator: ","))
        s.removeFillers = d.bool(forKey: Pref.removeFillers)
        return s
    }

    /// `pref.voice.language` garde un identifiant de locale ("auto", "fr-FR", "en-US"…).
    static func language(_ id: String) -> DictationLanguage { id.hasPrefix("fr") ? .fr : id.hasPrefix("en") ? .en : .auto }
    static func localeId(_ l: DictationLanguage) -> String { l.localeIdentifier ?? "auto" }
}

/// Dictée du composer : FondationSpeech (DictationSession). Moteurs : Apple sur le Mac (SpeechAnalyzer,
/// texte partiel en direct), modèle Whisper local et cloud par le démon ou le trousseau, avec repli sur
/// Apple. Requiert NSMicrophoneUsageDescription et NSSpeechRecognitionUsageDescription (Info.plist).
@MainActor
@Observable
final class DictationController {
    let session = DictationSession()
    var isRecording: Bool { session.isRecording || simulated }
    /// Préparation (autorisations) ou fin de transcription après l'arrêt.
    var isBusy: Bool { session.isBusy }
    var transcript: String { session.text }
    var levels: [Float] { simulated ? Self.simulatedLevels() : session.levels }
    /// État visuel de la pastille : écoute, préparation (autorisations, moteur) ou transcription du dernier segment.
    var voiceState: DictationVoiceState {
        if isRecording { return .listening }
        switch session.phase {
        case .preparing: return .preparing
        case .finishing: return .transcribing
        default: return .idle
        }
    }
    /// Dictée simulée (FONDATION_VOICE_SIMULATE) : niveau de voix synthétique, pour voir l'onde sans micro.
    private static func simulatedLevels() -> [Float] {
        let t = Date().timeIntervalSinceReferenceDate
        return (0..<32).map { i in
            let x = t * 7 - Double(31 - i) * 0.35
            let syllable = max(0, sin(x)) * (0.55 + 0.45 * sin(t * 1.3 + Double(i) * 0.2))
            return Float(min(1, 0.08 + syllable * 0.85))
        }
    }
    private(set) var errorMessage: String?
    /// Code d'erreur T3 (`microphone-blocked`, `start-failed`, `transcription-failed`, `no-speech`).
    private(set) var errorCode: String?
    /// Démon local (moteur Whisper et clés du coffre). Renseigné par le composer.
    @ObservationIgnored var baseURL: URL?
    /// Projet du composer : son dictionnaire s'ajoute au vocabulaire.
    @ObservationIgnored var projectId: String?
    @ObservationIgnored private var onText: ((String) -> Void)?
    @ObservationIgnored private var simulated = false
    @ObservationIgnored private var watcher: Task<Void, Never>?

    init() {
        if let code = ProcessInfo.processInfo.environment["FONDATION_VOICE_ERROR"] {
            errorCode = code
            errorMessage = Self.shortLabel(code)
        }
    }

    /// Libellés courts du pill d'erreur T3.
    static func shortLabel(_ code: String?) -> String {
        switch code {
        case "microphone-blocked": "Mic blocked"
        case "start-failed": "Couldn\u{2019}t start"
        case "transcription-failed": "Transcription failed"
        case "no-speech": "No speech heard"
        case "unavailable": "Voice input unavailable"
        default: "Voice input failed"
        }
    }

    private static func message(_ code: String) -> String {
        switch code {
        case "microphone-blocked": "Microphone or speech recognition permission denied. Enable it in System Settings > Privacy & Security."
        case "unavailable": "No dictation engine is available. Choose one in Settings > Voice."
        case "no-speech": "No speech was detected."
        case "transcription-failed": "Transcription failed."
        default: "Voice input could not start."
        }
    }

    /// "Dismiss voice input error".
    func dismissError() {
        errorCode = nil
        errorMessage = nil
        session.dismissError()
    }

    /// "Record again" / "Retry transcription" : relance une dictée avec le même rappel.
    func retry() {
        let cb = onText
        dismissError()
        if let cb { start(onText: cb) }
    }

    func toggle(onText: @escaping (String) -> Void) {
        if isRecording { stop() } else if !isBusy { start(onText: onText) }
    }

    /// T3 "Esc discards" : arrête la dictée sans garder le texte dicté (`onDiscard` remet le composer).
    @ObservationIgnored var onDiscard: (() -> Void)?
    @ObservationIgnored private var escMonitor: Any?

    func discard() {
        guard isRecording || isBusy else { return }
        simulated = false
        session.cancel()
        removeEscape()
        onDiscard?()
    }

    private func installEscape() {
        guard escMonitor == nil else { return }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard ev.keyCode == 53 else { return ev }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isRecording || self.isBusy else { return false }
                self.discard()
                return true
            }
            return handled ? nil : ev
        }
    }

    private func removeEscape() {
        if let m = escMonitor { NSEvent.removeMonitor(m) }
        escMonitor = nil
    }

    /// Démarre la dictée. `onText` reçoit le texte complet de la dictée à chaque mise à jour (partiel puis final).
    func start(onText: @escaping (String) -> Void) {
        guard !isRecording, !isBusy else { return }
        self.onText = onText
        dismissError()
        // FONDATION_VOICE_SIMULATE="texte" : dictée simulée sans micro (preuve robot, aucune autorisation demandée).
        if let text = ProcessInfo.processInfo.environment["FONDATION_VOICE_SIMULATE"] {
            simulated = true
            installEscape()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard self.simulated else { return }
                self.onText?(text)
            }
            return
        }
        installEscape()
        let env = baseURL.map(EnvironmentSpeechClient.init(baseURL:))
        session.start(settings: MacDictation.settings(projectId: projectId), backends: DictationBackends(environment: env, isMac: true)) { [weak self] text, final in
            guard let self else { return }
            if !text.isEmpty || final { self.onText?(text) }
            if final { self.removeEscape() }
        }
        watcher?.cancel()
        watcher = Task { @MainActor [weak self] in
            // Erreur de session (permission, moteur) : pill T3.
            while let self, !Task.isCancelled {
                if let e = self.session.error {
                    self.errorCode = e.rawValue
                    self.errorMessage = Self.message(e.rawValue)
                    self.removeEscape()
                    return
                }
                if self.session.phase == .idle && !self.isRecording { self.removeEscape(); return }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    /// Valide : arrête le micro, le texte final remplace le partiel.
    func stop() {
        if simulated { simulated = false; removeEscape(); return }
        session.stop()
    }

    func setLanguage(_ l: DictationLanguage) { session.setLanguage(l) }
}

/// Bouton micro du composer branché sur `DictationController`.
/// Clic : bascule (un second clic valide). Maintenu : parler tant que le bouton reste enfoncé.
/// ⌘⇧D bascule, Esc annule. Pendant l'écoute : onde du micro et croix « Cancel dictation ».
/// Clic droit : langue (Auto / Français / English). En cas d'erreur, pill T3 :
/// Dismiss, libellé court, puis "Record again" / "Retry" (Retry transcription) / "Settings" (Open voice settings).
struct DictationMicButton: View {
    @Environment(\.colorScheme) private var scheme
    let controller: DictationController
    /// Appelé juste avant le début d'une dictée (clic ou ⌘⇧D) : mémorise le texte déjà tapé.
    var onWillStart: (() -> Void)? = nil
    let onText: (String) -> Void
    @AppStorage(Pref.dictationMode) private var mode = "auto"
    @AppStorage(VoicePrefs.language) private var language = "auto"
    @State private var hover = false
    @State private var pressStart: Date?
    @State private var startedByPress = false
    /// Fin du dernier appui souris : le clic du bouton qui suit est déjà traité par le geste.
    @State private var lastPressEnd = Date.distantPast

    var body: some View {
        if controller.errorCode != nil {
            errorPill
        } else {
            let state = controller.voiceState
            let active = state != .idle
            // Repos : micro sobre. Dictée : pastille en verre, ✕ à gauche, onde au vrai niveau du micro.
            HStack(spacing: 0) {
                if active {
                    Button { controller.discard() } label: {
                        T3Icon(name: .x, size: 11, color: T3.fgMuted(scheme))
                            .frame(width: 22, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Cancel dictation (Esc)")
                    .accessibilityLabel("Cancel dictation")
                    .transition(.scale(scale: 0.5, anchor: .trailing).combined(with: .opacity))
                }
                micButton
            }
            .padding(.leading, active ? 3 : 0)
            .background {
                if active {
                    DictationPillBackground(state: state, levels: { controller.levels }, tint: T3.accent(scheme))
                        .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .trailing)))
                }
            }
            .animation(.dictationMorph, value: state)
        }
    }

    /// Glyphe du bouton : `mic` au repos, onde, respiration ou points pendant la dictée.
    @ViewBuilder private var micFace: some View {
        let state = controller.voiceState
        if state == .idle {
            Image(systemName: "mic")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(hover ? T3.fg(scheme) : T3.fgMuted(scheme))
                .transition(.scale(scale: 0.6).combined(with: .opacity))
        } else {
            // Isolé : seule cette vue suit les niveaux, à la cadence de l'écran.
            DictationVoiceGlyph(state: state, levels: { controller.levels }, tint: T3.accent(scheme),
                                bars: 7, barWidth: 2.5, spacing: 2.5, maxHeight: 16)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
        }
    }

    private var micButton: some View {
        Button {
            // Clic souris : déjà traité à l'appui. Raccourci ⌘⇧D ou accessibilité : bascule.
            if Date().timeIntervalSince(lastPressEnd) < 0.35 { return }
            if !controller.isRecording && !controller.isBusy { onWillStart?() }
            controller.toggle(onText: onText)
        } label: {
            ZStack { micFace }
            .frame(width: controller.voiceState == .idle ? 28 : 44, height: 28)
            .background(controller.voiceState == .idle && hover ? T3.fg(scheme).opacity(0.06) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(pressGesture)
        .contextMenu {
            Picker("Dictation language", selection: $language) {
                ForEach(DictationLanguage.allCases, id: \.rawValue) { Text($0.label).tag(MacDictation.localeId($0)) }
            }
            .pickerStyle(.inline)
        }
        .onChange(of: language) { _, v in controller.setLanguage(MacDictation.language(v)) }
        .modifier(MicButtonAccessibility(recording: controller.isRecording, value: controller.voiceState.accessibilityValue))
    }

    /// Appui souris sur le micro : démarre à l'appui, s'arrête au relâchement selon le mode.
    private var pressGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard pressStart == nil else { return }
                pressStart = Date()
                if !controller.isRecording && !controller.isBusy {
                    startedByPress = true
                    onWillStart?()
                    controller.start(onText: onText)
                }
            }
            .onEnded { _ in
                let held = pressStart.map { Date().timeIntervalSince($0) } ?? 0
                pressStart = nil
                lastPressEnd = Date()
                if startedByPress {
                    startedByPress = false
                    // Auto : maintenu = parler puis valider au relâchement ; clic court = bascule.
                    if mode == "hold" || (mode == "auto" && held >= 0.4) { controller.stop() }
                } else if controller.isRecording {
                    controller.stop()
                }
            }
    }

    private var errorPill: some View {
        let code = controller.errorCode
        let settings = code == "microphone-blocked" || code == "unavailable"
        let action: (label: String, text: String) = settings ? ("Open voice settings", "Settings")
            : code == "transcription-failed" ? ("Retry transcription", "Retry") : ("Record again", "Record again")
        return HStack(spacing: 6) {
            Button { controller.dismissError() } label: {
                T3Icon(name: .x, size: 12, color: T3.removed)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss voice input error")
            .help("Dismiss (Esc)")
            HStack(spacing: 6) {
                Image(systemName: "mic.slash").font(.system(size: 11))
                Text(DictationController.shortLabel(code)).lineLimit(1)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(T3.removed)
            .help(controller.errorMessage ?? "Voice input failed")
            .accessibilityElement(children: .combine)
            .accessibilityLabel(controller.errorMessage ?? "Voice input failed")
            Button {
                if settings {
                    controller.dismissError()
                    NotificationCenter.default.post(name: .fondationCommand, object: "settings")
                } else {
                    // "Record again" : nouvelle prise, le texte déjà tapé est repris comme au clic sur le micro.
                    onWillStart?()
                    controller.retry()
                }
            } label: {
                Text(action.text)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .overlay(Capsule().strokeBorder(T3.newComposerBorder(scheme), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(action.label)
        }
        .padding(2)
        .frame(height: 28)
        .background(Capsule().fill(T3.removed.opacity(0.06)))
        .overlay(Capsule().strokeBorder(T3.removed.opacity(0.24), lineWidth: 1))
        .onExitCommand { controller.dismissError() }
    }
}

/// Onde du micro : barres arrondies qui suivent les derniers niveaux.
struct DictationWaveform: View {
    let levels: [Float]
    var color: Color
    var bars = 5

    var body: some View {
        let recent = Array(levels.suffix(bars))
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<bars, id: \.self) { i in
                let v = i < recent.count ? CGFloat(recent[i]) : 0
                Capsule().fill(color).frame(width: 2.5, height: max(2.5, 14 * min(1, v)))
            }
        }
        .animation(.linear(duration: 0.08), value: levels)
        .accessibilityHidden(true)
    }
}

/// Entrée du rail du menu modèle : pastille de fond au survol et sur la sélection, barre bleue
/// collée au bord droit du rail pour le provider affiché.
private struct RailItemButton<Icon: View>: View {
    @Environment(\.colorScheme) private var scheme
    let selected: Bool
    let label: String
    let icon: Icon
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            icon
                .frame(width: 32, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(T3.fg(scheme).opacity(selected ? 0.09 : hover ? 0.05 : 0))
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .frame(width: 44, height: 36)
        .overlay(alignment: .trailing) {
            if selected {
                UnevenRoundedRectangle(topLeadingRadius: 1.5, bottomLeadingRadius: 1.5, style: .continuous)
                    .fill(T3.hex(0x346BF1)).frame(width: 2.5, height: 18)
            }
        }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// Aide et accessibilité du bouton micro (séparées : la chaîne entière faisait planter le
/// vérificateur de types en Release).
private struct MicButtonAccessibility: ViewModifier {
    let recording: Bool
    let value: String

    func body(content: Content) -> some View {
        content
            .help(recording ? "Finish dictation (\u{2318}\u{21E7}D) \u{00B7} Esc cancels" : "Dictate (\u{2318}\u{21E7}D) \u{00B7} click to toggle, hold to talk \u{00B7} right-click for language")
            .accessibilityLabel(recording ? "Stop voice input" : "Start voice input")
            .accessibilityValue(value)
            .accessibilityHint(recording ? "Press Escape to cancel" : "Hold to talk, or click to toggle")
    }
}
