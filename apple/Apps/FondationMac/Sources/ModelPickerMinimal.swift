import AppKit
import FondationKit
import SwiftUI

// Sélecteur de modèle minimal (Settings › Chat › Model picker : Minimal) et libellé de la puce du composer
// (Settings › Chat › Model label in composer). Le sélecteur complet reste ModelMenuPanel.

/// Style du sélecteur de modèle (`Pref.modelPickerStyle`).
enum ModelPickerStyle: String, CaseIterable, Sendable {
    case full, minimal
}

/// Libellé de la puce modèle du composer (`Pref.modelChipLabel`).
enum ModelChipLabelStyle: String, CaseIterable, Sendable {
    /// Logo, nom court, effort ("Opus 5.5 Medium").
    case full
    /// Logo et nom court ("Opus 5.5").
    case compact
    /// Logo seul, petit point d'effort ; détails dans l'infobulle.
    case icon
}

/// Ordre des lignes du sélecteur minimal : modèle courant, favoris, récents (sans doublon).
/// Sans favori ni récent, les premiers modèles du compte courant complètent la liste.
enum ModelPickerMinimalRows {
    static func suggested(models: [ModelOption], current: ModelOption?, favorites: [String],
                          recents: [String], fill: Int = 4) -> [ModelOption] {
        var out: [ModelOption] = []
        func add(_ id: String) {
            guard !out.contains(where: { $0.id == id }), let m = models.first(where: { $0.id == id }) else { return }
            out.append(m)
        }
        favorites.forEach(add)
        recents.forEach(add)
        if let c = current, !out.contains(where: { $0.id == c.id }) { out.insert(c, at: 0) }
        if out.count < 2 {
            let group = current?.groupName ?? models.first?.groupName
            for m in models where m.groupName == group && out.count < fill { add(m.id) }
        }
        return out
    }

    /// Libellés courts du segment d'effort (L M H XH Max).
    static func short(_ e: ReasoningEffort) -> String {
        switch e {
        case .low: "L"
        case .medium: "M"
        case .high: "H"
        case .xhigh: "XH"
        case .max: "Max"
        }
    }
}

/// Menu modèle minimal : une colonne de 264 pt comme un menu natif. Favoris et récents d'abord,
/// "More models" déplie tous les comptes, effort en segment compact, Fast et Thinking en bas.
/// Clavier : saisie = filtre, flèches, Retour, ⌘1 à ⌘9 (modelPicker.jump.N).
struct ModelMenuMinimalPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var model: String?
    @Binding var effort: String
    @Binding var fast: Bool
    let models: [ModelOption]
    var ultracode: Binding<Bool>?
    let current: ModelOption?
    var multi: Binding<[String]>? = nil
    let onClose: () -> Void

    @State private var query = ""
    @State private var expanded = false
    @State private var highlighted: String?
    @AppStorage("fu.modelFavorites") private var favoritesRaw = ""
    @AppStorage("fu.modelThinking") private var thinkingOn = true
    @AppStorage("fu.opencodeAgent") private var opencodeAgent = "build"
    @FocusState private var searchFocused: Bool
    @UIModeSetting private var uiMode
    private let recents = ModelRecents.shared

    static let width: CGFloat = 264

    private var effortValue: ReasoningEffort { ReasoningEffort(rawValue: effort) ?? .defaultEffort }
    private var line: Color { FStyle.fg(scheme).opacity(0.07) }
    private var favorites: [String] { favoritesRaw.split(separator: ",").map(String.init) }

    private var groups: [String] {
        var seen: [String] = []
        for m in models where !seen.contains(m.groupName) { seen.append(m.groupName) }
        return seen
    }

    private var suggested: [ModelOption] {
        ModelPickerMinimalRows.suggested(models: models, current: current, favorites: favorites,
                                         recents: recents.visible(available: models.map(\.id), excluding: favorites))
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var searchResults: [ModelOption] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return models.filter { $0.label.localizedCaseInsensitiveContains(q) || $0.groupName.localizedCaseInsensitiveContains(q) }
    }

    /// Autres modèles, par compte, quand "More models" est déplié (`shown` : ids des suggestions).
    private func others(_ group: String, shown: Set<String>) -> [ModelOption] {
        models.filter { $0.groupName == group && !shown.contains($0.id) }
    }

    /// Lignes visibles dans l'ordre affiché (flèches, Retour, ⌘1 à ⌘9).
    private var rows: [ModelOption] {
        if searching { return searchResults }
        let suggested = suggested
        let shown = Set(suggested.map(\.id))
        return suggested + (expanded ? groups.flatMap { others($0, shown: shown) } : [])
    }

    /// Données d'un rendu, calculées une fois : chaque ligne relisait `rows` (suggestions, récents,
    /// tous les comptes), soit un rendu en O(n²) à chaque survol ou frappe.
    private struct Snapshot {
        var suggested: [ModelOption]
        var groups: [String]
        var others: [String: [ModelOption]]
        var jumps: [String: Int]
        var favorites: Set<String>
        var moreCount: Int
    }

    private var snapshot: Snapshot {
        let suggested = suggested
        let shown = Set(suggested.map(\.id))
        let groups = groups
        var others: [String: [ModelOption]] = [:]
        for g in groups { others[g] = self.others(g, shown: shown) }
        let visible = searching ? searchResults : suggested + (expanded ? groups.flatMap { others[$0] ?? [] } : [])
        var jumps: [String: Int] = [:]
        for (i, m) in visible.prefix(9).enumerated() where jumps[m.id] == nil { jumps[m.id] = i }
        return Snapshot(suggested: suggested, groups: groups, others: others, jumps: jumps,
                        favorites: Set(favorites), moreCount: others.values.reduce(0) { $0 + $1.count })
    }

    private func pick(_ m: ModelOption) {
        multi?.wrappedValue = []
        model = m.id
        effort = m.effortKeeping(effort)
        recents.record(m.id)
        onClose()
    }

    private func move(_ dir: Int) {
        let list = rows
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == (highlighted ?? current?.id) } ?? (dir > 0 ? -1 : list.count)
        highlighted = list[max(0, min(list.count - 1, i + dir))].id
    }

    var body: some View {
        let snap = snapshot
        VStack(spacing: 0) {
            search
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        if searching {
                            let results = searchResults
                            if results.isEmpty {
                                Text("No models found")
                                    .font(.system(size: 13)).foregroundStyle(FStyle.fgMuted(scheme))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            ForEach(results) { m in row(m, showGroup: true, snap: snap) }
                        } else {
                            ForEach(snap.suggested) { m in row(m, showGroup: snap.groups.count > 1, snap: snap) }
                            moreRow(count: snap.moreCount)
                            if expanded {
                                ForEach(snap.groups, id: \.self) { g in
                                    let list = snap.others[g] ?? []
                                    if !list.isEmpty {
                                        header(g)
                                        ForEach(list) { m in row(m, showGroup: false, snap: snap) }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.never)
                .frame(maxHeight: expanded || searching ? 300 : nil)
                .fixedSize(horizontal: false, vertical: !(expanded || searching))
                .onChange(of: highlighted) { _, id in
                    if let id { withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(id) } }
                }
            }
            // Simple mode (PLAN 2.3): the model list only. Reasoning effort, Fast, Thinking and agents are advanced.
            if uiMode == .advanced {
                Rectangle().fill(line).frame(height: 1)
                reasoning
                toggles
            }
        }
        .frame(width: Self.width)
        .padding(1)
        .fPopoverChrome()
        .onAppear { searchFocused = true }
        .onAppear { ModelPickerJump.shared.retain { n in jump(n) } }
        .task { await recents.refresh() }
        .onDisappear { ModelPickerJump.shared.release() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model picker")
    }

    private func jump(_ n: Int) {
        let list = rows
        guard n >= 1, n <= min(9, list.count) else { return }
        pick(list[n - 1])
    }

    private var search: some View {
        HStack(spacing: 6) {
            FIcon(name: .search, size: 13, color: FStyle.fgMuted(scheme).opacity(0.6))
            TextField("", text: $query, prompt: Text("Search models").foregroundColor(FStyle.fgMuted(scheme)))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(FStyle.fg(scheme))
                .focused($searchFocused)
                .onSubmit {
                    let list = rows
                    if let m = list.first(where: { $0.id == highlighted }) ?? (searching ? list.first : nil) { pick(m) }
                }
                .onKeyPress(.downArrow) { move(1); return .handled }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onChange(of: query) { _, _ in highlighted = searching ? searchResults.first?.id : nil }
                .accessibilityLabel("Search models")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .overlay(alignment: .bottom) { Rectangle().fill(line).frame(height: 1) }
    }

    private func header(_ t: String) -> some View {
        Text(t)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(FStyle.fgMuted(scheme))
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .frame(height: 22, alignment: .bottomLeading)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ m: ModelOption, showGroup: Bool, snap: Snapshot) -> some View {
        let picks = multi?.wrappedValue ?? []
        let selected = picks.count > 1 ? picks.contains(m.id) : m.id == current?.id
        let index = snap.jumps[m.id]
        let isFavorite = snap.favorites.contains(m.id)
        // Survol tenu par la ligne : un survol ne réévalue plus tout le panneau.
        return HoverHost { rowHovered in
        let lit = highlighted == m.id || rowHovered
        Button { pick(m) } label: {
            HStack(spacing: 7) {
                ProviderAccountMark(name: m.groupName, appearance: m.appearance, badgeSize: 9) {
                    ProviderLogo(provider: m.provider, size: 14)
                }
                .frame(width: 16)
                Text(m.shortLabel).font(.system(size: 13)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                if showGroup && m.groupName != m.provider {
                    Text(m.groupName).font(.system(size: 11)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1)
                }
                if isFavorite {
                    FIcon(name: .star, size: 9, color: FStyle.hex(0xE5A50A), filled: true)
                        .accessibilityLabel("Favorite")
                }
                Spacer(minLength: 4)
                if let index {
                    Text("⌘\(index + 1)")
                        .font(.system(size: 11))
                        .foregroundStyle(FStyle.fgMuted(scheme).opacity(lit ? 1 : 0.7))
                        .accessibilityLabel("Shortcut Command \(index + 1)")
                }
                FIcon(name: .check, size: 12, color: FStyle.fg(scheme)).opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(lit ? FStyle.fg(scheme).opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                var f = favorites
                if let i = f.firstIndex(of: m.id) { f.remove(at: i) } else { f.append(m.id) }
                favoritesRaw = f.joined(separator: ",")
            }
        }
        .accessibilityLabel(m.groupName == m.provider ? m.label : "\(m.label), \(m.groupName)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .id(m.id)
    }

    private func moreRow(count: Int) -> some View {
        Group {
            if count > 0 {
                Button { withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() } } label: {
                    HStack(spacing: 7) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(FStyle.fgMuted(scheme))
                            .frame(width: 16)
                        Text(expanded ? "Fewer models" : "More models")
                            .font(.system(size: 13)).foregroundStyle(FStyle.fgMuted(scheme))
                        Spacer()
                        if !expanded {
                            Text("\(count)").font(.system(size: 11)).foregroundStyle(FStyle.fgMuted(scheme).opacity(0.7))
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Fewer models" : "More models, \(count)")
            }
        }
    }

    private var reasoning: some View {
        let choices = current?.effortChoices ?? ReasoningEffort.allCases
        return HStack(spacing: 8) {
            Text("Reasoning").font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
            Spacer(minLength: 0)
            FSegmented {
                ForEach(Array(choices.enumerated()), id: \.element) { i, e in
                    FSegment(title: ModelPickerMinimalRows.short(e), width: e == .max ? 34 : 26, selected: e == effortValue,
                              position: choices.count == 1 ? .only : i == 0 ? .first : i == choices.count - 1 ? .last : .middle) {
                        effort = e.rawValue
                    }
                    .help(e.title)
                    .accessibilityLabel(e.title)
                    .accessibilityAddTraits(e == effortValue ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
    }

    @ViewBuilder private var toggles: some View {
        let p = (current?.provider ?? "").lowercased()
        let thinking = p == "claude" || p.hasPrefix("cursor")
        let agents = current?.agents ?? []
        if current?.supportsFast == true || thinking || ultracode != nil || !agents.isEmpty {
            HStack(spacing: 12) {
                if current?.supportsFast == true { miniToggle("Fast", icon: .zap, isOn: $fast) }
                if thinking { miniToggle("Thinking", icon: nil, isOn: $thinkingOn) }
                if let ultracode { miniToggle("Ultracode", icon: .ultracode, isOn: ultracode) }
                if !agents.isEmpty {
                    let value = agents.contains(opencodeAgent) ? opencodeAgent : agents[0]
                    Menu {
                        ForEach(agents, id: \.self) { a in
                            Button { opencodeAgent = a } label: {
                                if a == value { Label(a.capitalized, systemImage: "checkmark") } else { Text(a.capitalized) }
                            }
                        }
                    } label: {
                        Text("Agent: \(value.capitalized)").font(.system(size: 12))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("Agent, \(value.capitalized)")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .overlay(alignment: .top) { Rectangle().fill(line).frame(height: 1) }
        }
    }

    private func miniToggle(_ title: String, icon: FIconName?, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: 3) {
                if let icon { FIcon(name: icon, size: 11, color: FStyle.fgMuted(scheme)) }
                Text(title).font(.system(size: 12)).foregroundStyle(FStyle.fg(scheme).opacity(0.85))
            }
        }
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .accessibilityLabel(title)
    }
}

/// Petit point d'effort de la puce "Icon only" : plus l'effort est haut, plus il est plein.
struct ModelEffortDot: View {
    @Environment(\.colorScheme) private var scheme
    let effort: ReasoningEffort
    var size: CGFloat = 6

    private var level: Double {
        switch effort {
        case .low: 0.3
        case .medium: 0.5
        case .high: 0.7
        case .xhigh: 0.85
        case .max: 1
        }
    }

    var body: some View {
        Circle()
            .fill(FStyle.hex(0x346BF1).opacity(level))
            .frame(width: size, height: size)
            .overlay(Circle().stroke(scheme == .dark ? FStyle.hex(0x141414) : .white, lineWidth: 1.5))
            .accessibilityHidden(true)
    }
}
