import AVFoundation
import FondationKit
import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Vues du composer iOS fixe mobile (viewport 393 x 852) :
// 1. MobileTriggerMenu    : tiroir des déclencheurs `@` `$` `/` `#` au-dessus du composer.
// 2. MobileModelPicker    : popover modèle empilé (rail providers + recherche, "Reasoning", "Permissions").
// 3. MobileDictation : dictée (Speech) et pilule d'erreur ("Mic blocked", Settings / Retry / Record again).

// MARK: - 1. Tiroir des déclencheurs

struct MobileTriggerMenu: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var controller: ComposerTriggerController
    let onSelect: (ComposerTriggerItem) -> Void
    let onViewInstructions: (String) -> Void

    private var surface: Color { scheme == .dark ? FStyle.hex(0x101010) : FStyle.hex(0xFFFFFF, 0.96) }
    private var secondary: Color { FStyle.fgMuted(scheme) }

    var body: some View {
        if let trigger = controller.trigger {
            VStack(alignment: .leading, spacing: 0) {
                if let text = controller.placeholderText {
                    Text(text)
                        .font(.scaled(12))
                        .foregroundStyle(secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)
                        .padding(.bottom, 13)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(controller.items.enumerated()), id: \.element.id) { idx, item in
                                if let header = SkillSourceKind.groupHeader(controller.items, at: idx, query: trigger.query) {
                                    Text(header)
                                        .font(.scaled(12, weight: .medium))
                                        .foregroundStyle(secondary)
                                        .padding(.horizontal, 8)
                                        .frame(height: 28, alignment: .bottomLeading)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                row(item, kind: trigger.kind, highlighted: idx == controller.highlighted)
                            }
                        }
                        .padding(8)
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(288, CGFloat(controller.items.count) * 36 + 16))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 0, bottomTrailingRadius: 0,
                                       topTrailingRadius: 16, style: .continuous)
                    .fill(surface)
                    .overlay(UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 0, bottomTrailingRadius: 0,
                                                    topTrailingRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(scheme == .dark ? 0.05 : 0), lineWidth: 1))
                    .shadow(color: .black.opacity(0.6), radius: 16, y: 10)
            )
            .padding(.horizontal, 12)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(trigger.kind.menuTitle)
        }
    }

    private func row(_ item: ComposerTriggerItem, kind: ComposerTriggerKind, highlighted: Bool) -> some View {
        Button { onSelect(item) } label: {
            HStack(spacing: 8) {
                glyph(item.glyph)
                (Text(item.titlePrefix ?? "").foregroundColor(secondary) + Text(item.title).foregroundColor(FStyle.fg(scheme)))
                    .font(.scaled(12, weight: .medium))
                    .lineLimit(1)
                    .layoutPriority(1)
                if let sub = item.subtitle {
                    Text(sub).font(.scaled(12)).foregroundStyle(secondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 0)
                if let badge = item.badge {
                    Text(kind == .skill ? badge.skillLabel : badge.label)
                        .font(.scaled(11, weight: .medium))
                        .foregroundStyle(secondary)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(FStyle.pill(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted ? Color.white.opacity(scheme == .dark ? 0.04 : 0) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((item.titlePrefix ?? "") + item.title)
        .contextMenu {
            if let path = item.instructionsPath {
                Button("View instructions") { onViewInstructions(path) }
            }
        }
    }

    @ViewBuilder private func glyph(_ g: ComposerItemGlyph) -> some View {
        switch g {
        case .none: EmptyView()
        case .folder: FIcon(name: .folder, size: 16, color: secondary)
        case .file(let token):
            let tint = FileIconToken.colors[token] ?? FileIconToken.colors["default"]!
            Image(systemName: "doc.fill").font(.scaled(13))
                .foregroundStyle(FStyle.hex(scheme == .dark ? tint.1 : tint.0))
                .frame(width: 16, height: 16)
        case .pullRequest(let state):
            FIcon(name: .gitPullRequest, size: 16, color: prColor(state))
                .accessibilityLabel(state.capitalized)
        }
    }

    private func prColor(_ state: String) -> Color {
        switch state {
        case "merged": return FStyle.hex(0xA371F7)
        case "closed": return FStyle.removed
        case "draft": return FStyle.fgMuted(scheme)
        default: return FStyle.added
        }
    }
}

/// Feuille "View instructions" : contenu du fichier SKILL.md / commande.
struct MobileInstructionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let path: String
    var body: some View {
        NavigationStack {
            ScrollView {
                Text((try? String(contentsOfFile: path, encoding: .utf8)) ?? path)
                    .font(.scaled(13, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .textSelection(.enabled)
            }
            .navigationTitle((path as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .mobileColorScheme()
    }
}

// MARK: - 2. Sélecteur de modèle

struct MobileModelOption: Identifiable, Hashable {
    let id: String
    let label: String
    let provider: String
    /// Descripteur `fastMode` du modèle (`supports_fast_mode`, règle Claude par défaut).
    var supportsFast: Bool = false
    /// Descripteur `agent` (OpenCode : build, plan).
    var agents: [String] = []
    /// [wave19] Descripteurs `select` génériques du modèle.
    var selects: [ModelSelectDescriptor] = []
    /// [threads-A] usesChatGptSharing(provider): the model's provider draws on a ChatGPT plan.
    var chatGptSharing: Bool = false
    var authEmail: String? = nil
    /// Compte qui sert le modèle : id, nom affiché et marque (couleur, badge, typo).
    var instanceId: String = ""
    var group: String = ""
    var appearance = ProviderAppearance()
    /// Efforts du modèle (manifeste côté démon) ; vide = liste inconnue, les cinq niveaux.
    var efforts: [String] = []
    /// Effort de départ du modèle (Opus 5.6 : Medium, Sonnet 5.5 : High).
    var defaultEffort: String? = nil
    /// [w4] Modèle du fil absent du catalogue du fournisseur : affiché « Unavailable ».
    var unavailable = false
    /// Fournisseur amont d'un modèle d'agent (OpenCode `azure/...` : « Azure »), affiché à côté du nom court.
    var upstream: String? = nil

    /// Groupe du sélecteur : un groupe par compte (« Claude », « Claude Work »...).
    var groupName: String { group.isEmpty ? provider : group }

    /// Niveaux de "Reasoning" proposés pour ce modèle.
    var effortChoices: [MobileEffort] {
        let own = efforts.compactMap(MobileEffort.init(rawValue:))
        return own.isEmpty ? MobileEffort.allCases : own
    }

    /// Effort gardé en passant sur ce modèle : le courant s'il existe, sinon le défaut du modèle,
    /// sinon le niveau inférieur le plus proche (même règle que le démon).
    func effortKeeping(_ current: String) -> String {
        let choices = effortChoices.map(\.rawValue)
        if choices.contains(current) { return current }
        if let d = defaultEffort, choices.contains(d) { return d }
        let order = MobileEffort.allCases.map(\.rawValue)
        let rank = order.firstIndex(of: current) ?? 1
        return order[..<rank].reversed().first(where: choices.contains) ?? choices.first ?? current
    }

    /// "claude-opus-5-6" ou "Claude Opus 5.6" -> "Opus 5.6" (libellé court).
    var shortLabel: String { MobileModelOption.short(label) }

    static func short(_ raw: String) -> String {
        var words: [String] = []
        for part in raw.split(whereSeparator: { $0 == "-" || $0 == " " }).map(String.init)
        where !["claude", "gpt"].contains(part.lowercased()) {
            if part.allSatisfy(\.isNumber), let last = words.last, last.allSatisfy({ $0.isNumber || $0 == "." }) {
                words[words.count - 1] = last + "." + part
            } else {
                words.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }
        return words.isEmpty ? raw : words.joined(separator: " ")
    }

    static let claudeDefaults: [MobileModelOption] = [
        .init(id: "claude-opus-5-6", label: "Claude Opus 5.6", provider: "Claude"), // Fast : Google Cloud seulement
        .init(id: "claude-opus-5-5", label: "Claude Opus 5.5", provider: "Claude", supportsFast: true),
        .init(id: "claude-sonnet-5-5", label: "Claude Sonnet 5.5", provider: "Claude"),
        .init(id: "claude-fable-5-2", label: "Claude Fable 5.2", provider: "Claude", supportsFast: true),
        .init(id: "claude-haiku-5-5", label: "Claude Haiku 5.5", provider: "Claude"),
    ]

    /// Modèles du daemon par provider. [threads-B] Lib/modelOptions.ts computeModelOptions : seuls les providers activés, installés et
    /// authentifiés donnent des modèles (un provider désactivé n'est plus dans /api/providers ; `available`
    /// faux = non installé ; `authRequired` = non authentifié). Les Claude d'abord, comme le Mac.
    static func merged(_ providers: [ProviderInstanceStatus]) -> [MobileModelOption] {
        let usable = providers.filter { $0.available && $0.authRequired == nil }
        let isClaude = { (p: ProviderInstanceStatus) in p.driverKind == "claude" || p.label.lowercased().contains("claude") }
        var out: [MobileModelOption] = []
        var seen = Set<String>()
        // Ordre de la liste des fournisseurs choisi dans les réglages (le démon renvoie la liste triée).
        for p in usable {
            let claude = isClaude(p)
            let provider = claude ? "Claude" : p.label
            // Plusieurs comptes Claude : chacun garde ses modèles, clé qualifiée hors compte principal.
            let group = claude && p.label != "Claude Code" ? p.label : provider
            for m in p.models {
                let key = ComposerSendTarget.key(instance: p.instanceId, model: m.id, providers: providers)
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                out.append(.init(id: key, label: m.label, provider: provider,
                                 supportsFast: m.supportsFastMode ?? TurnModelOptionsPayload.claudeModelSupportsFastMode(m.id),
                                 agents: m.agents ?? [], selects: m.options ?? [],
                                 chatGptSharing: p.subscriptionSharing == true,
                                 authEmail: p.authEmail,
                                 instanceId: p.instanceId, group: group, appearance: p.appearance,
                                 efforts: m.efforts ?? [], defaultEffort: m.defaultEffort,
                                 upstream: m.upstream))
            }
        }
        return out
    }
}

enum MobileEffort: String, CaseIterable, Identifiable {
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
}

/// Popover modèle sur téléphone (254 x 527) : rail + liste en haut, "Reasoning" dessous, "Permissions" en pied.
struct MobileModelPicker: View {
    @Environment(\.colorScheme) private var scheme
    let models: [MobileModelOption]
    @Binding var model: String?
    /// Modèle du thread ou du provider par défaut, coché tant que rien n'est choisi.
    var fallbackModel: String?
    @Binding var effort: String
    @Binding var permission: String
    let permissionLabel: String
    let onClose: () -> Void

    @AppStorage("fondation.mobile.favoriteModels") private var favoritesRaw = ""
    /// Settings › Chat › Model picker : "minimal" = sans rail, une liste (favoris d'abord, puis le reste).
    @AppStorage(MobileModelPickerPrefs.style) private var pickerStyle = "full"
    @State private var query = ""
    @State private var providerFilter: String?
    @State private var favoritesOnly = false
    @State private var showMore = false
    @State private var showPermissions = false
    @State private var policyDenial: String?
    @FocusState private var searchFocused: Bool
    /// Simple mode (PLAN 2.3): one list, no reasoning, no permission menu.
    @UIModeSetting private var uiMode
    private var minimal: Bool { uiMode == .simple || pickerStyle == "minimal" }

    private var line: Color { FStyle.fg(scheme).opacity(0.07) }
    private var favorites: Set<String> { Set(favoritesRaw.split(separator: ",").map(String.init)) }
    private var current: MobileModelOption? {
        models.first { $0.id == model } ?? models.first { $0.id == fallbackModel } ?? models.first
    }
    private var effortValue: MobileEffort { MobileEffort(rawValue: effort) ?? .medium }

    private var providers: [String] {
        var seen: [String] = []
        for m in models where !seen.contains(m.groupName) { seen.append(m.groupName) }
        return seen
    }

    private var selectedProvider: String { providerFilter ?? current?.groupName ?? providers.first ?? "Claude" }
    /// "<name> · Limited until <time>" while the selected account is limited (same copy as the Mac).
    private var limitedTitle: String? {
        models.first { $0.groupName == selectedProvider }.flatMap {
            ProviderAccountLookup.limitedTitle(selectedProvider, instanceId: $0.instanceId, accounts: ProviderAccountBook.shared.accounts, now: Date())
        }
    }

    private var filtered: [MobileModelOption] {
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { return models.filter { $0.label.localizedCaseInsensitiveContains(q) } }
        // Favoris lus une fois (et non une fois par modèle : `favorites` relit la préférence).
        let favorites = favorites
        if favoritesOnly { return models.filter { favorites.contains($0.id) } }
        if minimal {
            let currentId = current?.id
            let first = models.filter { $0.id == currentId || favorites.contains($0.id) }
            let firstIds = Set(first.map(\.id))
            return first + models.filter { !firstIds.contains($0.id) }
        }
        return models.filter { $0.groupName == selectedProvider }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if !minimal { rail }
                list
            }
            .frame(height: 224)
            if uiMode == .advanced {
                Rectangle().fill(line).frame(height: 1)
                reasoning
                footer
            }
        }
        .frame(width: 252)
        .background(scheme == .dark ? MStyle.popover : FStyle.hex(0xFFFFFF))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(FStyle.fg(scheme).opacity(0.1), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model picker")
        .alert("Provider not allowed", isPresented: Binding(get: { policyDenial != nil }, set: { if !$0 { policyDenial = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(policyDenial ?? "") }
    }

    private var rail: some View {
        VStack(spacing: 4) {
            railButton(label: "Favorites", selected: favoritesOnly) {
                FIcon(name: .star, size: 20, color: FStyle.fg(scheme), filled: true)
            } action: { favoritesOnly = true; providerFilter = nil }
            Rectangle().fill(line).frame(width: 36, height: 1)
            ForEach(providers, id: \.self) { p in
                railButton(label: p, selected: !favoritesOnly && p == selectedProvider) {
                    MobileOptionLogo(option: models.first { $0.groupName == p }, fallback: p, size: 20)
                } action: { favoritesOnly = false; providerFilter = p; showMore = false }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
        .frame(width: 44)
        .overlay(alignment: .trailing) { Rectangle().fill(line).frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Providers")
    }

    private func railButton<C: View>(label: String, selected: Bool, @ViewBuilder icon: () -> C,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) { icon().frame(width: 36, height: 36).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .frame(width: 44)
            .overlay(alignment: .trailing) {
                if selected { Capsule().fill(FStyle.hex(0xE879F9)).frame(width: 3, height: 20).padding(.trailing, 4) }
            }
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                FIcon(name: .search, size: 14, color: FStyle.fgMuted(scheme).opacity(0.7))
                TextField("", text: $query, prompt: Text("Search models...").foregroundColor(FStyle.fgMuted(scheme)))
                    .textFieldStyle(.plain)
                    .font(.scaled(14))
                    .foregroundStyle(FStyle.fg(scheme))
                    .focused($searchFocused)
                    .accessibilityLabel("Search models")
            }
            .frame(height: 26)
            .padding(.bottom, 4)
            .overlay(alignment: .bottom) { Rectangle().fill(FStyle.fg(scheme).opacity(0.25)).frame(height: 1) }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    let all = filtered
                    let head = minimal ? 4 : 1
                    let visible = (query.isEmpty && !showMore) ? Array(all.prefix(head)) : all
                    let favs = favorites
                    let currentId = current?.id
                    if query.isEmpty && !favoritesOnly && !minimal, let t = limitedTitle {
                        Text(t).font(.scaled(12, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                            .padding(.horizontal, 8).frame(minHeight: 24, alignment: .leading).accessibilityAddTraits(.isHeader)
                    }
                    if all.isEmpty {
                        Text(favoritesOnly ? "No favorite models" : "No models found.")
                            .font(.scaled(13)).foregroundStyle(FStyle.fgMuted(scheme))
                            .padding(8)
                    }
                    ForEach(visible) { m in modelRow(m, currentId: currentId, favorites: favs) }
                    if query.isEmpty && all.count > head {
                        Button { showMore.toggle() } label: {
                            Text(showMore ? "Show less" : minimal ? "More models" : "Show more")
                                .font(.scaled(14))
                                .foregroundStyle(FStyle.fgMuted(scheme))
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }
            .scrollIndicators(.never)
        }
    }

    private func modelRow(_ m: MobileModelOption, currentId: String?, favorites: Set<String>) -> some View {
        let selected = m.id == currentId
        let fav = favorites.contains(m.id)
        return HStack(spacing: 8) {
            Button {
                // La politique de l'organisation peut refuser le pilote du modèle.
                if let denial = MSManagedPolicy.shared.providerDenial(driver: m.provider, label: m.groupName) {
                    policyDenial = "\(denial) Choose another model."
                    return
                }
                model = m.id
                effort = m.effortKeeping(effort)
                onClose()
            } label: {
                HStack(spacing: 8) {
                    MobileOptionLogo(option: m, size: 16)
                    Text(m.label).font(.scaled(14)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if let u = m.upstream { Text(u).font(.scaled(12)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1) }
                    if m.unavailable { Text("Unavailable").font(.scaled(11)).foregroundStyle(FStyle.fgMuted(scheme)) } // [w4]
                    if selected { FIcon(name: .check, size: 14, color: FStyle.fgMuted(scheme)) }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(m.label), \(m.groupName)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button {
                var f = favorites
                if fav { f.remove(m.id) } else { f.insert(m.id) }
                favoritesRaw = f.sorted().joined(separator: ",")
            } label: {
                FIcon(name: .star, size: 13, color: FStyle.fgMuted(scheme), filled: fav).frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(fav ? "Remove from favorites" : "Add to favorites")
        }
        .padding(.leading, 8)
        .frame(height: 36)
        .background(selected ? FStyle.fg(scheme).opacity(0.09) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private var reasoning: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Reasoning").font(.scaled(14)).foregroundStyle(FStyle.fgMuted(scheme))
                Spacer()
                Text(current?.shortLabel ?? "").font(.scaled(12)).foregroundStyle(FStyle.fgMuted(scheme))
            }
            .frame(height: 33)
            .overlay(alignment: .bottom) { Rectangle().fill(line).frame(height: 1) }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            VStack(spacing: 2) {
                ForEach(current?.effortChoices ?? MobileEffort.allCases) { e in
                    Button { effort = e.rawValue } label: {
                        HStack {
                            Text(e.title).font(.scaled(14)).foregroundStyle(FStyle.fg(scheme))
                            Spacer()
                            if e == effortValue { FIcon(name: .check, size: 14, color: FStyle.fg(scheme)) }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(e == .medium ? "\(e.title) Default" : e.title)
                    .accessibilityAddTraits(e == effortValue ? .isSelected : [])
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Reasoning")
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Menu {
                Picker("Permissions", selection: $permission) {
                    Text("Supervised").tag("supervised")
                    Text("Auto-accept edits").tag("auto_accept_edits")
                    Text("Full access").tag("full_access")
                }
            } label: {
                HStack(spacing: 6) {
                    FIcon(name: .shieldOff, size: 13, color: FStyle.fgMuted(scheme))
                    Text(permissionLabel).font(.scaled(12))
                    FIcon(name: .chevronUp, size: 11, color: FStyle.fgMuted(scheme))
                }
                .foregroundStyle(FStyle.fgMuted(scheme))
                .padding(.horizontal, 8)
                .frame(height: 28)
            }
            .accessibilityLabel("Permissions: \(permissionLabel)")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .overlay(alignment: .top) { Rectangle().fill(line).frame(height: 1) }
    }
}

/// Logo provider : Claude (étoile orange), OpenAI / Codex, Antigravity (arche), marques officielles
/// des agents ACP (OpenCode, Gemini, Kiro, Pi : FondationKit `ProviderBrandMark`), logo ACP pour un
/// agent ACP sans marque connue, pastille d'initiales sinon. `hint` : nom de l'instance, indice de secours.
struct MobileProviderLogo: View {
    @Environment(\.colorScheme) private var scheme
    let provider: String
    var size: CGFloat = 16
    var hint: String? = nil
    var body: some View {
        let p = provider.lowercased()
        switch ProviderBrand.resolve(provider, hint) ?? (p.contains("gpt") ? .codex : nil) {
        case .claude?:
            FIcon(name: .claude, size: size)
        case .codex?:
            FIcon(name: .openai, size: size, color: FStyle.fg(scheme))
        case .antigravity?:
            // Marque Antigravity (image du bundle, AntigravityMark).
            Image("AntigravityMark").resizable().interpolation(.high).scaledToFit().frame(width: size, height: size)
        case let b? where b.hasVectorMark:
            ProviderBrandMark(brand: b, size: size, tint: FStyle.fg(scheme))
        default:
            if MobileAcpLogo.matches(p) {
                MobileAcpLogo(size: size)
            } else {
                ProviderInitialsMark(label: hint ?? provider, size: size)
            }
        }
    }
}

/// Logo du fournisseur d'une option avec le badge de son compte (couleur, initiales, typo).
struct MobileOptionLogo: View {
    let option: MobileModelOption?
    var fallback: String = "Claude"
    var size: CGFloat = 16
    var body: some View {
        ProviderAccountMark(name: option?.groupName ?? fallback, appearance: option?.appearance ?? ProviderAppearance(),
                            badgeSize: max(9, size * 0.62)) {
            MobileProviderLogo(provider: option?.provider ?? fallback, size: size)
        }
    }
}

/// Puce modèle du composer (style apps Claude / Codex) : logo du fournisseur avec le badge du compte et
/// nom court (« Opus 5.5 ») sur une seule ligne. L'effort reste dans le menu « Thread settings » et dans le
/// libellé d'accessibilité ; `showsDetail` l'ajoute en petit libellé secondaire quand la place le permet.
/// Texte seul, sans capsule ni logo (sauf mode « icon »), 36 pt visibles, zone de toucher 44 pt.
struct MobileComposerModelChip: View {
    let option: MobileModelOption?
    var fallback: String = "claude"
    let effort: String
    var fast = false
    var showsDetail = false
    /// Settings › Chat › Model label : "icon" = logo seul avec un point d'effort.
    var iconOnly = false
    /// Simple mode (PLAN 2.3): the model name alone, no effort. The label setting applies in advanced mode.
    @UIModeSetting private var uiMode
    private var detailShown: Bool { showsDetail && !iconShown && uiMode == .advanced }
    private var iconShown: Bool { iconOnly && uiMode == .advanced }

    private var name: String { option?.shortLabel ?? MobileModelOption.short(ComposerSendTarget.split(fallback).model) }

    private var detail: String {
        let e = option.map { $0.effortKeeping(effort) } ?? effort
        var parts = [MobileEffort(rawValue: e)?.title ?? "Medium"]
        if fast && option?.supportsFast == true { parts.append("Fast") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 5) {
            // Calm composer: the name alone; the logo stays only in the "icon" label mode.
            if iconShown {
                MobileOptionLogo(option: option, fallback: fallback, size: 20)
                    .overlay(alignment: .topTrailing) {
                        MobileEffortDot(effort: option.map { $0.effortKeeping(effort) } ?? effort).offset(x: 2, y: -2)
                    }
            } else {
                Text(name)
                    .font(.scaled(14, weight: .medium))
                    .foregroundStyle(MStyle.fg)
            }
            if detailShown {
                Text(detail)
                    .font(.scaled(12))
                    .foregroundStyle(MStyle.muted)
            }
            Image(systemName: "chevron.down")
                .font(.scaled(9, weight: .bold))
                .foregroundStyle(MStyle.muted)
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(height: 36)
        .frame(height: 44)
        .contentShape(Capsule())
    }
}

/// Logo d'une instance du démon (fil, sous-agent) avec le badge de son compte (`\.providerMarks`).
struct MobileInstanceLogo: View {
    @Environment(\.providerMarks) private var marks
    let instanceId: String
    var size: CGFloat = 16
    var body: some View {
        let m = marks[instanceId]
        ProviderAccountMark(name: m?.name ?? instanceId, appearance: m?.appearance ?? ProviderAppearance(),
                            badgeSize: max(9, size * 0.62)) {
            MobileProviderLogo(provider: m.map { $0.driverKind == "claude" ? "claude" : $0.name } ?? instanceId, size: size, hint: instanceId)
        }
    }
}

// MARK: - 3. Dictée et pilule d'erreur

/// Codes d'erreur de la dictée (useEnvironmentSpeechInput) et libellés courts de la pilule.
enum MobileVoiceError: String {
    case microphoneBlocked = "microphone-blocked"
    case unavailable
    case startFailed = "start-failed"
    case interrupted
    case transcriptionFailed = "transcription-failed"
    case noSpeech = "no-speech"
    case microphoneFailed = "microphone-failed"

    var shortLabel: String {
        switch self {
        case .microphoneBlocked: "Mic blocked"
        case .unavailable: "Voice input unavailable"
        case .startFailed: "Couldn’t start"
        case .interrupted: "Recording interrupted"
        case .transcriptionFailed: "Transcription failed"
        case .noSpeech: "No speech heard"
        case .microphoneFailed: "Mic failed"
        }
    }

    /// Action : "Settings" (Open voice settings), "Retry" (Retry transcription) ou "Record again".
    var action: (label: String, text: String) {
        switch self {
        case .microphoneBlocked, .unavailable: ("Open voice settings", "Settings")
        case .transcriptionFailed: ("Retry transcription", "Retry")
        default: ("Record again", "Record again")
        }
    }
}

@MainActor
@Observable
final class MobileDictation {
    /// Une seule dictée pour toute l'app.
    static let shared = MobileDictation()
    /// Dictée possible sur cet appareil : Apple (SpeechAnalyzer ou reconnaissance locale), ou un autre
    /// moteur (Mac, cloud) choisi dans Settings > Voice.
    static var speechAvailable: Bool {
        if AppleSpeech.modernAvailable { return true }
        if SFSpeechRecognizer()?.isAvailable ?? false { return true }
        return DictationSettings.load().engine != .apple
    }
    /// Moteurs, repli, découpage, aperçu en direct : FondationSpeech (DictationSession).
    let session = DictationSession()
    var recording: Bool { session.isRecording }
    /// Autorisations et moteur en cours de préparation,
    /// ou fin de transcription après l'arrêt.
    var preparing: Bool { session.isBusy || debugPreparing }
    /// Texte de la dictée en cours (partiel), affiché dans le champ par MSGlobalVoiceOwner.
    var partial: String { session.text }
    var levels: [Float] { session.levels }
    /// État visuel de la pastille du micro (DictationVoiceVisuals) : écoute, préparation ou transcription.
    var voiceState: DictationVoiceState {
        if recording { return .listening }
        if debugPreparing { return .preparing }
        switch session.phase {
        case .preparing: return .preparing
        case .finishing: return .transcribing
        default: return .idle
        }
    }
    private var debugPreparing = false
    private var injectedError: MobileVoiceError?
    var error: MobileVoiceError? {
        get { injectedError ?? session.error.flatMap { MobileVoiceError(rawValue: $0.rawValue) } }
        set { injectedError = newValue; if newValue == nil { session.dismissError() } }
    }
    @ObservationIgnored private var onText: ((String) -> Void)?
    @ObservationIgnored private var onPartial: ((String) -> Void)?
    /// Last live text (kept if the final comes back empty), journal take being delivered (MSGlobalVoice).
    @ObservationIgnored private var lastPartial = ""
    @ObservationIgnored private(set) var deliveredTakeId: UUID?
    @ObservationIgnored private weak var store: FondationStoreViewModel?

    init() {
        if let raw = ProcessInfo.processInfo.environment["FONDATION_VOICE_ERROR"] ?? UserDefaults.standard.string(forKey: "FONDATION_VOICE_ERROR") {
            injectedError = MobileVoiceError(rawValue: raw)
        }
        #if DEBUG
        // Preuve de l'état "Preparing voice input" sans demander d'autorisation au simulateur.
        if (UserDefaults.standard.string(forKey: "FONDATION_VOICE_PREPARING") ?? ProcessInfo.processInfo.environment["FONDATION_VOICE_PREPARING"]) == "1" { debugPreparing = true }
        #endif
    }

    /// Environnement connecté : moteurs « Mac » et cloud avec la clé du coffre du démon.
    func bind(_ store: FondationStoreViewModel) { self.store = store }

    func toggle(onText: @escaping (String) -> Void) {
        if recording { stop() } else { start(onText: onText) }
    }

    /// `onText` reçoit le texte final ; `onPartial` le texte partiel pendant l'écoute.
    func start(onText: @escaping (String) -> Void, onPartial: ((String) -> Void)? = nil) {
        injectedError = nil
        self.onText = onText
        self.onPartial = onPartial
        var env: EnvironmentSpeechClient?
        if let store, store.isConnected { env = EnvironmentSpeechClient(baseURL: store.baseURL) }
        let settings = DictationSettings.load()
        // Aucune perte : l'audio de chaque prise est écrit sur le disque au fil de l'eau (récupérable après un
        // kill, retranscrit plus tard si le moteur échoue). Live Activity, alertes micro : MobileDictationLive.swift.
        session.journal = DictationJournal(root: DictationJournal.defaultRoot())
        session.originKey = MSGlobalVoice.shared.ownerKey
        session.originLabel = MSGlobalVoice.shared.label
        MSDictationLive.shared.willStart()
        lastPartial = ""
        session.start(settings: settings, backends: DictationBackends(environment: env, isMac: false)) { [weak self] text, final in
            guard let self else { return }
            if final { // an empty final never wipes what the field showed (issue #16)
                self.deliveredTakeId = text.isEmpty ? nil : self.session.lastTranscribedId
                if let kept = [text, self.lastPartial].first(where: { !$0.isEmpty }) { self.onText?(kept) }
                self.deliveredTakeId = nil; self.lastPartial = ""
                self.onPartial?("")
            } else { if !text.isEmpty { self.lastPartial = text }; self.onPartial?(text) }
        }
    }

    /// Stopped from the Live Activity while another app is in front: alive until the text is final (#19).
    func stop() { if session.isRecording { MSDictationLive.shared.holdWhileFinishing() }; session.stop() }

    /// Pause / reprise (bouton Pause de la Live Activity, bannière de pause).
    func pause() { session.pause() }
    func resume() { session.resume() }
    /// Environnement connecté pour les moteurs du Mac (récupération des dictées enregistrées).
    var backends: DictationBackends {
        var env: EnvironmentSpeechClient?
        if let store, store.isConnected { env = EnvironmentSpeechClient(baseURL: store.baseURL) }
        return DictationBackends(environment: env, isMac: false)
    }

    /// "Cancel dictation" (appui long ou action d'accessibilité) : arrête sans insérer le texte.
    func cancel() {
        onPartial?("")
        onText = nil
        onPartial = nil
        session.cancel()
        debugPreparing = false
    }

    func dismissError() { error = nil }

    func retry() {
        guard let onText else { error = nil; return }
        start(onText: onText, onPartial: onPartial)
    }
}

/// Pilule d'erreur (data-slot voice-input-pill, variante error) : libellé court, action, Dismiss.
struct MobileVoiceErrorPill: View {
    @Environment(\.colorScheme) private var scheme
    let error: MobileVoiceError
    let onAction: () -> Void
    let onDismiss: () -> Void
    @UIModeSetting private var uiMode

    var body: some View {
        // Simple mode (PLAN 6): the shared FInlineError. Advanced keeps the pill.
        if uiMode == .simple { simpleBody } else { standardBody }
    }

    /// One line: warning mark and label, Retry (or the error's own action), close.
    private var simpleBody: some View {
        HStack(spacing: 4) {
            FInlineError(error.shortLabel, retry: error.action.text == "Retry" ? onAction : nil)
                .fixedSize(horizontal: false, vertical: true)
            if error.action.text != "Retry" {
                Button(error.action.text, action: onAction)
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .accessibilityLabel(error.action.label)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark").imageScale(.small).foregroundStyle(.secondary)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss voice input error")
        }
        .padding(.leading, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Voice input failed")
    }

    @ViewBuilder private var standardBody: some View {
        let red = MStyle.danger
        HStack(spacing: 6) {
            Text(error.shortLabel)
                .font(.scaled(12, weight: .medium))
                .foregroundStyle(red)
                .lineLimit(1)
                .padding(.leading, 8)
            Button(action: onAction) {
                Text(error.action.text)
                    .font(.scaled(12, weight: .medium))
                    .foregroundStyle(red)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(red.opacity(0.12))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(error.action.label)
            Button(action: onDismiss) {
                FIcon(name: .x, size: 12, color: red).frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss voice input error")
        }
        .padding(2)
        .background(red.opacity(0.06))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(red.opacity(0.24), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Voice input failed")
    }
}

/// Sélecteur de fichiers iOS : UIDocumentPickerViewController, plusieurs fichiers, copie locale.
struct MobileDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        vc.allowsMultipleSelection = true
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls) }
    }
}

/// Appareil photo (ComposerCamera.tsx "Take Photo") : UIImagePickerController plein écran, image JPEG.
struct MobileCameraPicker: UIViewControllerRepresentable {
    let onCapture: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let vc = UIImagePickerController()
        vc.sourceType = .camera
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onCapture: onCapture, dismiss: { dismiss() }) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onCapture: (Data) -> Void
        let dismiss: () -> Void
        init(onCapture: @escaping (Data) -> Void, dismiss: @escaping () -> Void) { self.onCapture = onCapture; self.dismiss = dismiss }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.85) { onCapture(data) }
            dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { dismiss() }
    }
}

/// Feuille native "Thread settings" de l'app iOS (ThreadSettingsSheet.tsx) :
/// sections par fournisseur (modèle, badge Default, coche, étoile favori), Options (Reasoning, Ultracode,
/// Fast Mode, Runtime), Catalog (Manage hidden models), recherche "Find a model" en bas.
/// Les choix ne s'appliquent qu'au "Done" ; la croix les abandonne.
struct MobileThreadSettingsSheet: View {
    let models: [MobileModelOption]
    @Binding var model: String?
    var fallbackModel: String?
    @Binding var effort: String
    @Binding var permission: String
    /// Composer text: "ultrathink" in it controls Claude's reasoning.
    var promptText: String = ""
    /// [threads-B2] Rafraîchit le catalogue, renvoie l'erreur (« Could not refresh models »).
    var onRefresh: (() async -> String?)? = nil
    @State private var ultrathinkAlert = false
    @State private var b2Alert: (title: String, message: String)?

    static func reasoningFromPrompt(_ text: String, provider: String?) -> Bool {
        guard let p = provider?.lowercased(), p.contains("claude") else { return false }
        return text.range(of: "ultrathink", options: .caseInsensitive) != nil
    }

    @Environment(\.dismiss) private var dismiss
    @AppStorage("fondation.mobile.favoriteModels") private var favoritesRaw = ""
    @AppStorage("fondation.mobile.hiddenModels") private var hiddenRaw = ""
    /// Derniers modèles validés (plus récent d'abord), section « Recent » sous les favoris ;
    /// liste partagée avec le Mac par le KV du démon (`ModelRecents`).
    private let recents = ModelRecents.shared
    @AppStorage("fondation.mobile.ultracode") private var ultracode = false
    @AppStorage("fondation.mobile.fastMode") private var fastMode = false
    @AppStorage("fondation.mobile.thinking") private var thinking = true
    @AppStorage("fondation.mobile.agent") private var agentPick = ""
    /// Settings › Chat › Model picker : "minimal" = favoris et récents, autres modèles derrière "More models".
    @AppStorage(MobileModelPickerPrefs.style) private var pickerStyle = "full"
    @State private var showAllModels = false
    @State private var draftModel: String?
    @State private var draftEffort = "medium"
    @State private var draftPermission = "full_access"
    @State private var manageHidden = false
    @State private var didAppear = false
    @State private var query = ""
    @State private var collapsed: Set<String> = []
    @State private var favoritesOnly = false
    @State private var showLegacy = false
    @State private var providerFilter: String?
    @FocusState private var searchFocused: Bool

    private var favorites: Set<String> { Set(favoritesRaw.split(separator: ",").map(String.init)) }
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }
    private var selected: String? { draftModel ?? fallbackModel ?? models.first?.id }
    private var selectedOption: MobileModelOption? { models.first { $0.id == selected } }

    private var providers: [String] {
        var seen: [String] = []
        for m in models where !seen.contains(m.groupName) { seen.append(m.groupName) }
        return seen
    }

    /// thread-settings-sheet-state.ts : un modèle "legacy" reste masqué sauf s'il est affiché, favori,
    /// ou si "Show legacy models" / "Manage hidden models" est actif. Le démon ne donne pas isLegacy :
    /// un modèle est legacy quand la même famille (libellé sans numéros) a une version plus récente.
    private var legacyIds: Set<String> {
        func split(_ label: String) -> (String, [Int]) {
            var family: [String] = []
            var version: [Int] = []
            for w in label.split(separator: " ") {
                let parts = w.split(separator: ".").map { Int($0) }
                if !parts.isEmpty, parts.allSatisfy({ $0 != nil }) { version += parts.compactMap { $0 } }
                else { family.append(String(w)) }
            }
            return (family.joined(separator: " ").lowercased(), version)
        }
        var best: [String: [Int]] = [:]
        let keyed = models.map { m -> (MobileModelOption, String, [Int]) in
            let (f, v) = split(m.label)
            return (m, m.groupName + "|" + f, v)
        }
        for (_, k, v) in keyed where !v.isEmpty {
            if let b = best[k] { if !v.lexicographicallyPrecedes(b) { best[k] = v } } else { best[k] = v }
        }
        return Set(keyed.compactMap { m, k, v in
            guard !v.isEmpty, let b = best[k], v.lexicographicallyPrecedes(b) else { return nil }
            return m.id
        })
    }

    private var hasLegacyModels: Bool { !legacyIds.isEmpty }

    /// Simple mode (PLAN 2.3): the minimal list and no Options section (reasoning, runtime, Fast are advanced).
    @UIModeSetting private var uiMode
    private var minimal: Bool { uiMode == .simple || pickerStyle == "minimal" }

    /// Mode minimal : comptes visibles seulement après "More models" ou pendant une recherche.
    private var showsProviderSections: Bool { !minimal || showAllModels || !isUnfiltered }

    /// Mode minimal : modèle choisi, favoris, récents ; sans eux, les premiers modèles de son compte.
    private var suggestedModels: [MobileModelOption] {
        guard isUnfiltered else { return [] }
        var out: [MobileModelOption] = []
        func add(_ m: MobileModelOption) { if !out.contains(where: { $0.id == m.id }) { out.append(m) } }
        if let s = selectedOption { add(s) }
        favoriteModels.forEach(add)
        recentModels.forEach(add)
        if out.count < 2, let g = selectedOption?.groupName ?? models.first?.groupName {
            for m in models where m.groupName == g && out.count < 4 && !hidden.contains(m.id) { add(m) }
        }
        return out
    }

    private var isUnfiltered: Bool {
        !favoritesOnly && providerFilter == nil && query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func visible(_ provider: String) -> [MobileModelOption] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let legacy = legacyIds
        return models.filter { m in
            m.groupName == provider
                && (providerFilter == nil || providerFilter == provider)
                && (q.isEmpty || m.label.localizedCaseInsensitiveContains(q) || provider.localizedCaseInsensitiveContains(q))
                && (manageHidden || !hidden.contains(m.id) || m.id == selected)
                && (!favoritesOnly || favorites.contains(m.id))
                && (manageHidden || showLegacy || !legacy.contains(m.id) || m.id == selected || favorites.contains(m.id))
        }
    }

    private var favoriteModels: [MobileModelOption] {
        isUnfiltered ? models.filter { favorites.contains($0.id) } : []
    }

    /// Trois derniers modèles validés, hors favoris (déjà au-dessus) et hors modèles disparus.
    private var recentModels: [MobileModelOption] {
        guard isUnfiltered else { return [] }
        return recents.visible(available: models.map(\.id), excluding: Array(favorites.union(hidden)))
            .compactMap { id in models.first { $0.id == id } }
    }

    /// En-tête : modèle choisi (logo et badge du compte), compte, effort ; en Liquid Glass.
    private var summaryCard: some View {
        let opt = selectedOption
        let effortTitle = MobileEffort(rawValue: draftEffort)?.title ?? "Medium"
        return HStack(spacing: 12) {
            MobileOptionLogo(option: opt, fallback: selected ?? "Claude", size: 26)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(opt?.shortLabel ?? selected.map(MobileModelOption.short) ?? "Choose model")
                    .font(.scaled(17, weight: .semibold)).foregroundStyle(MStyle.fg)
                    .lineLimit(1)
                Text([opt?.groupName, effortTitle, (opt?.supportsFast == true && fastMode) ? "Fast" : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.scaled(13)).foregroundStyle(MStyle.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .mobileComposerGlass(RoundedRectangle(cornerRadius: 18, style: .continuous),
                             fallback: MStyle.groupedCard, border: MStyle.control)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Selected model: \(opt?.label ?? selected ?? "none"), \(opt?.groupName ?? ""), \(effortTitle)")
    }

    /// Efforts du modèle choisi en pastilles (une ligne, défilante), au lieu d'un écran poussé.
    private var effortChips: some View {
        let choices = selectedOption?.effortChoices ?? MobileEffort.allCases
        return VStack(alignment: .leading, spacing: 8) {
            Text("Reasoning").font(.scaled(15)).foregroundStyle(MStyle.fg)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(choices) { e in
                        let on = e.rawValue == draftEffort
                        Button { withAnimation(MobileMotion.snappy) { draftEffort = e.rawValue } } label: {
                            Text(e == .xhigh ? "X-High" : e.title)
                                .font(.scaled(14, weight: on ? .semibold : .regular))
                                .foregroundStyle(on ? MStyle.onPrimary : MStyle.fg)
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                // Même teinte d'accent que les interrupteurs et l'envoi du composer.
                                .background(on ? MStyle.primary : MStyle.fg.opacity(0.08), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(e.rawValue == selectedOption?.defaultEffort ? "\(e.title), default" : e.title)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    var body: some View {
        NavigationStack {
            List {
                if !minimal {
                Section { summaryCard }
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                }
                if minimal && isUnfiltered {
                    Section {
                        ForEach(suggestedModels) { m in modelRow(m, showProvider: true) }
                        Button {
                            withAnimation(MobileMotion.snappy) { showAllModels.toggle() }
                        } label: {
                            HStack {
                                Text(showAllModels ? "Fewer models" : "More models").foregroundStyle(MStyle.fg)
                                Spacer()
                                Image(systemName: "chevron.down").font(.scaled(13, weight: .semibold))
                                    .foregroundStyle(MStyle.muted)
                                    .rotationEffect(.degrees(showAllModels ? 180 : 0))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(MStyle.groupedCard)
                        .accessibilityLabel(showAllModels ? "Fewer models" : "More models")
                    }
                }
                if !minimal && !favoriteModels.isEmpty {
                    Section {
                        if !collapsed.contains("__favorites") {
                            ForEach(favoriteModels) { m in modelRow(m, showProvider: true) }
                        }
                    } header: {
                        sectionHeader(key: "__favorites", count: favoriteModels.count) {
                            Image(systemName: "star.fill").font(.scaled(14)).foregroundStyle(MStyle.muted)
                            Text("Favorites").font(.scaled(15)).foregroundStyle(MStyle.muted)
                        }
                    }
                }
                if !minimal && !recentModels.isEmpty {
                    Section {
                        if !collapsed.contains("__recent") {
                            ForEach(recentModels) { m in modelRow(m, showProvider: true) }
                        }
                    } header: {
                        sectionHeader(key: "__recent", count: recentModels.count, name: "Recent") {
                            Image(systemName: "clock").font(.scaled(14)).foregroundStyle(MStyle.muted)
                            Text("Recent").font(.scaled(15)).foregroundStyle(MStyle.muted)
                        }
                    }
                }
                // [threads-B2] ThreadSettingsSheet.tsx 1259-1270 : liste vide.
                if favoriteModels.isEmpty && providers.allSatisfy({ visible($0).isEmpty }) && !(minimal && isUnfiltered) {
                    Section {
                        Text(favoritesOnly && providerFilter == nil && query.trimmingCharacters(in: .whitespaces).isEmpty
                             ? "No favorite models"
                             : !isUnfiltered ? "No matching models" : "No available models")
                            .font(.scaled(14)).foregroundStyle(MStyle.muted)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                    .listRowBackground(Color.clear)
                }
                ForEach(showsProviderSections ? providers : [], id: \.self) { p in
                    let rows = visible(p)
                    if !rows.isEmpty {
                        Section {
                            if !collapsed.contains(p) {
                                ForEach(rows) { m in modelRow(m) }
                            }
                        } header: {
                            sectionHeader(key: p, count: rows.count, name: p) {
                                let first = models.first { $0.groupName == p }
                                MobileOptionLogo(option: first, fallback: p, size: 18)
                                let limited = first.flatMap { ProviderAccountLookup.limitedTitle(p, instanceId: $0.instanceId, accounts: ProviderAccountBook.shared.accounts, now: Date()) }
                                Text(limited ?? p).font(first?.appearance.nameFont(size: 15) ?? .system(size: 15)).foregroundStyle(MStyle.muted)
                            }
                        }
                    }
                }
                // [threads-A] ChatGptSharingStatus above Options for the selected provider.
                if let opt = selectedOption, opt.chatGptSharing {
                    Section { MobileThreadAChatGptSharing(email: opt.authEmail) }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                if uiMode == .advanced {
                Section {
                    // [ios-threads] "ultrathink" dans le texte du prompt (Claude) fixe le
                    // raisonnement ; l'option affiche "Reasoning controlled by prompt" au lieu de s'ouvrir.
                    if Self.reasoningFromPrompt(promptText, provider: models.first { $0.id == selected }?.provider) {
                        Button { ultrathinkAlert = true } label: {
                            LabeledContent("Reasoning", value: MobileEffort(rawValue: draftEffort)?.title ?? "Medium")
                        }
                        .foregroundStyle(MStyle.fg)
                        .alert("Reasoning controlled by prompt", isPresented: $ultrathinkAlert) {
                            Button("OK", role: .cancel) {}
                        } message: {
                            Text("Your prompt contains \"ultrathink\" in the text. Remove it to change this option.")
                        }
                    } else {
                        effortChips
                    }
                    // ThreadSettingsSheet.tsx : descripteur booléen "Thinking" (SwitchRow), Claude et Cursor seulement.
                    if TurnModelOptionsPayload.supportsThinking(providerName: models.first { $0.id == selected }?.provider) {
                        Toggle("Thinking", isOn: $thinking).toggleStyle(.mobileRow)
                    }
                    Toggle("Ultracode", isOn: $ultracode).toggleStyle(.mobileRow)
                    // Descripteurs du modèle choisi (ThreadSettingsSheet.tsx) : Fast Mode et Agent seulement s'il les a.
                    if selectedOption?.supportsFast == true {
                        Toggle("Fast Mode", isOn: $fastMode).toggleStyle(.mobileRow)
                    }
                    if let agents = selectedOption?.agents, !agents.isEmpty {
                        NavigationLink {
                            MobileSettingsChoiceList(title: "Agent", options: agents.map { ($0, $0.capitalized) },
                                                     selection: Binding(get: { agents.contains(agentPick) ? agentPick : agents[0] },
                                                                        set: { agentPick = $0 }))
                        } label: {
                            LabeledContent("Agent", value: (agents.contains(agentPick) ? agentPick : agents[0]).capitalized)
                        }
                    }
                    // [wave19] Descripteurs select génériques du modèle (écran de choix titré
                    // par le libellé, « Option » sans libellé).
                    MobileWave19ModelSelectRows(descriptors: selectedOption?.selects ?? [])
                    if !minimal {
                    NavigationLink {
                        MobileSettingsChoiceList(title: "Runtime",
                                                 options: [("supervised", "Supervised"), ("auto_accept_edits", "Auto-accept edits"),
                                                           ("full_access", "Full access")],
                                                 selection: $draftPermission)
                    } label: {
                        LabeledContent("Runtime", value: runtimeLabel)
                    }
                    }
                } header: {
                    Text("Options").textCase(nil)
                }
                }
                if !minimal {
                Section {
                    Toggle("Manage hidden models", isOn: $manageHidden).toggleStyle(.mobileRow)
                } header: {
                    Text("Catalog").textCase(nil)
                }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(MStyle.screen)
            .tint(MStyle.primary)
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable {
                if let onRefresh, let err = await onRefresh() { b2Alert = ("Could not refresh models", err) }
            }
            .alert(b2Alert?.title ?? "", isPresented: Binding(get: { b2Alert != nil }, set: { if !$0 { b2Alert = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(b2Alert?.message ?? "") }
            // ThreadSettingsSheet.tsx : barre du bas = bouton filtres rond + champ "Find a model".
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark").foregroundStyle(MStyle.fg) }
                        .accessibilityLabel("Close").accessibilityIdentifier("fd.model.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // [threads-B2] Un modèle masqué ne s'applique pas.
                        if let d = draftModel, d != model, hidden.contains(d) || !models.contains(where: { $0.id == d }) {
                            b2Alert = ("Model unavailable", "Set up this provider on web or desktop, or select another model.")
                            return
                        }
                        model = draftModel
                        effort = draftEffort
                        permission = draftPermission
                        if let d = draftModel { recents.record(d) }
                        dismiss()
                    } label: { Image(systemName: "checkmark") }
                        .fAccentProminentButton(glass: false)
                        .accessibilityLabel("Done")
                }
            }
        }
        .presentationDetents(minimal ? [.medium, .large] : [.large])
        .presentationDragIndicator(.visible)
        .mobileColorScheme()
        .onAppear {
            // [threads-B] onAppear runs again when the sheet redraws: initialize once, or every
            // collapse tap was reset at once (provider groups never opened or closed).
            guard !didAppear else { return }
            didAppear = true
            draftModel = model
            draftEffort = effort
            draftPermission = permission
            // ThreadSettingsSheet.tsx PRIMARY_PROVIDER_DRIVERS : Claude, Codex, Antigravity ouverts par défaut ;
            // les autres fournisseurs restent repliés sauf s'ils contiennent le modèle choisi.
            let sel = selected
            collapsed = Set(providers.filter { p in
                let k = p.lowercased()
                let primary = k.contains("claude") || k.contains("codex") || k.contains("antigravity")
                return !primary && !models.contains { $0.groupName == p && $0.id == sel }
            })
        }
    }

    private func sectionHeader<L: View>(key: String, count: Int, name: String = "Favorites",
                                        @ViewBuilder label: () -> L) -> some View {
        Button {
            withAnimation(MobileMotion.snappy) {
                if collapsed.contains(key) { collapsed.remove(key) } else { collapsed.insert(key) }
            }
        } label: {
            HStack(spacing: 8) {
                label()
                Spacer()
                Image(systemName: "chevron.up").font(.scaled(13, weight: .semibold))
                    .foregroundStyle(MStyle.muted)
                    .rotationEffect(.degrees(collapsed.contains(key) ? 180 : 0))
            }
            .textCase(nil)
            // [threads-B] The whole header row toggles: with a plain button the
            // Spacer took no taps, so a tap in the middle of the row did nothing.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(count) model\(count == 1 ? "" : "s")")
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Menu {
                Toggle("Favorites only", isOn: $favoritesOnly)
                Picker("Provider", selection: $providerFilter) {
                    Text("All providers").tag(String?.none)
                    ForEach(providers, id: \.self) { p in Text(p).tag(String?.some(p)) }
                }
                .pickerStyle(.menu)
                if hasLegacyModels {
                    Toggle("Show legacy models", isOn: $showLegacy)
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.scaled(19, weight: .medium))
                    .foregroundStyle(favoritesOnly || providerFilter != nil || showLegacy ? MStyle.primary : MStyle.fg)
                    .frame(width: 48, height: 48)
                    .mobileComposerGlass(Circle(), fallback: MStyle.chipStrong, border: MStyle.control)
            }
            .accessibilityLabel("Model filters")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.scaled(17, weight: .medium)).foregroundStyle(MStyle.fg)
                TextField("", text: $query, prompt: Text("Find a model").foregroundStyle(MStyle.muted))
                    .font(.scaled(17))
                    .foregroundStyle(MStyle.fg)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityLabel("Find a model")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(MStyle.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear model search")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .mobileComposerGlass(Capsule(), fallback: MStyle.chipStrong, border: MStyle.control)
        }
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var runtimeLabel: String {
        switch draftPermission {
        case "supervised": "Supervised"
        case "auto_accept_edits": "Auto-accept edits"
        default: "Full access"
        }
    }

    private func modelRow(_ m: MobileModelOption, showProvider: Bool = false) -> some View {
        let isSelected = m.id == selected
        let isFavorite = favorites.contains(m.id)
        return HStack(spacing: 10) {
            Button {
                draftModel = m.id
                // Effort que ce modèle accepte (défaut du modèle quand le niveau courant n'existe pas).
                draftEffort = m.effortKeeping(draftEffort)
            } label: {
                HStack(spacing: 8) {
                    if showProvider { MobileOptionLogo(option: m, size: 16) }
                    Text(m.label).font(.scaled(17)).foregroundStyle(MStyle.fg)
                    if let u = m.upstream { Text(u).font(.scaled(13)).foregroundStyle(MStyle.muted).lineLimit(1) }
                    if hidden.contains(m.id) { Text("Hidden").font(.scaled(12)).foregroundStyle(MStyle.muted) }
                    if m.unavailable { Text("Unavailable").font(.scaled(12)).foregroundStyle(MStyle.fg) } // [w4]
                    if m.id == fallbackModel {
                        Text("Default").font(.scaled(12, weight: .semibold)).foregroundStyle(MStyle.muted)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(MStyle.screen, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    Spacer(minLength: 4)
                    if isSelected { Image(systemName: "checkmark").font(.scaled(16, weight: .semibold)).foregroundStyle(MStyle.primary) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(m.label)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            // [threads-B] ThreadSettingsRows.shared.tsx ModelRow : en mode "Manage hidden models", l'oeil
            // (Show model / Hide model) s'ajoute avant l'étoile, qui reste.
            if manageHidden {
                let isHidden = hidden.contains(m.id)
                Button { toggle(&hiddenRaw, m.id) } label: {
                    Image(systemName: isHidden ? "eye.slash" : "eye").font(.scaled(17))
                        .foregroundStyle(isHidden ? MStyle.muted : MStyle.fg)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isHidden ? "Show model: \(m.provider), \(m.label)" : "Hide model: \(m.provider), \(m.label)")
            }
            Button { toggle(&favoritesRaw, m.id) } label: {
                Image(systemName: isFavorite ? "star.fill" : "star").font(.scaled(17)).foregroundStyle(MStyle.muted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFavorite ? "Remove from favorites: \(m.provider), \(m.label)" : "Add to favorites: \(m.provider), \(m.label)")
            .accessibilityAddTraits(isFavorite ? .isSelected : [])
        }
        .listRowBackground(MStyle.groupedCard)
    }

    private func toggle(_ raw: inout String, _ id: String) {
        var set = raw.split(separator: ",").map(String.init)
        if let i = set.firstIndex(of: id) { set.remove(at: i) } else { set.append(id) }
        raw = set.joined(separator: ",")
    }
}

/// Écran de choix poussé (Reasoning, Runtime) : liste groupée, coche sur la valeur, retour automatique.
struct MobileSettingsChoiceList: View {
    let title: String
    let options: [(String, String)]
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            ForEach(options, id: \.0) { value, label in
                Button {
                    selection = value
                    dismiss()
                } label: {
                    HStack {
                        Text(label).foregroundStyle(MStyle.fg)
                        Spacer()
                        if selection == value { Image(systemName: "checkmark").foregroundStyle(MStyle.primary) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityAddTraits(selection == value ? .isSelected : [])
                .listRowBackground(MStyle.groupedCard)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MStyle.screen)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
