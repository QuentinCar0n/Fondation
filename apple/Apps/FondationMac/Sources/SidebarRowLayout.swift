import AppKit
import FondationKit
import SwiftUI

/// Mise en page des cartes de thread de la sidebar, copie du modèle (`jL`, `ML`, `PL`, `LL`, `YL`) :
/// jetons placés sur les lignes Top / Middle / Bottom / Hidden, formes (Icon only / Icon and name,
/// One line / Wrap to two lines), espaceurs, hauteur fixe (`keep`) ou ajustée. Enregistré au format
/// (`top`, `middle`, `bottom`, `hidden`, `keep`, jetons `id` ou `id:forme`) dans `pref.appearance.sidebarRowLayout`.
struct SidebarRowLayout: Codable, Equatable {
    var top: [String]
    var middle: [String]
    var bottom: [String]
    var hidden: [String]
    var keep: [String]

    static let key = "pref.appearance.sidebarRowLayout"
    static let lines = ["top", "middle", "bottom", "hidden"]
    static let lineNames = ["top": "Top", "middle": "Middle", "bottom": "Bottom", "hidden": "Hidden"]

    /// Jetons (`jL`) et libellés exacts.
    static let tokens: [(id: String, label: String)] = [
        ("title", "Chat title"), ("projectIcon", "Project icon"), ("projectName", "Project name"),
        ("environment", "Environment"), ("branch", "Branch and worktree"), ("terminals", "Running terminals"),
        ("pullRequest", "Pull request"), ("issues", "Linked issues"), ("agents", "Provider"),
        ("subagents", "Running subagents"), ("time", "Time and status"), ("spacer", "Spacer"),
    ]
    /// Formes (`ML`) : la première est la forme par défaut.
    static let forms: [String: [String]] = ["environment": ["wide", "compact"], "branch": ["wide", "compact"], "title": ["truncate", "wrap"]]
    static func formLabel(_ f: String) -> String {
        switch f {
        case "compact": "Icon only"
        case "wide": "Icon and name"
        case "truncate": "One line"
        default: "Wrap to two lines"
        }
    }
    static func label(_ id: String) -> String { tokens.first { $0.id == id }?.label ?? id }

    /// Default (design review NAV-1): two lines, title and status, then project, machine and badges.
    /// The machine shows only when several machines are connected (`SidebarCardContent.environment`).
    static let standard = SidebarRowLayout(
        top: ["title", "spacer", "time"],
        middle: ["projectIcon", "projectName", "environment:wide", "spacer", "terminals", "subagents", "pullRequest", "issues", "agents"],
        bottom: [],
        hidden: ["branch:wide"],
        keep: [])

    subscript(line line: String) -> [String] {
        get { switch line { case "top": top; case "middle": middle; case "bottom": bottom; default: hidden } }
        set { switch line { case "top": top = newValue; case "middle": middle = newValue; case "bottom": bottom = newValue; default: hidden = newValue } }
    }

    static func id(_ token: String) -> String { String(token.split(separator: ":").first ?? "") }
    static func form(_ token: String) -> String? {
        let parts = token.split(separator: ":").map(String.init)
        guard let allowed = forms[parts.first ?? ""] else { return nil }
        if parts.count > 1, allowed.contains(parts[1]) { return parts[1] }
        return allowed.first
    }

    /// Lecture tolérante (`LL`) : jetons inconnus ignorés, doublons retirés, le titre jamais caché,
    /// jetons manquants remis à leur ligne par défaut. Ancien format Fondation ([[String]]) : défaut.
    static func decode(_ json: String) -> SidebarRowLayout {
        guard let data = json.data(using: .utf8), let raw = try? JSONDecoder().decode(Partial.self, from: data) else { return standard }
        let given = lines.contains { (raw[$0] ?? []).isEmpty == false }
        var out = SidebarRowLayout(top: [], middle: [], bottom: [], hidden: [], keep: [])
        var seen = Set<String>()
        func add(_ line: String, _ token: String) {
            let i = id(token)
            guard tokens.contains(where: { $0.id == i }) else { return }
            if i == "spacer" { if line != "hidden" { out[line: line].append("spacer") }; return }
            guard !seen.contains(i) else { return }
            seen.insert(i)
            let normalized = form(token).map { "\(i):\($0)" } ?? i
            out[line: (i == "title" && line == "hidden") ? "middle" : line].append(normalized)
        }
        for l in lines { for t in (given ? raw[l] : standard[line: l]) ?? [] { add(l, t) } }
        for l in lines { for t in standard[line: l] where id(t) != "spacer" { add(l, t) } }
        let keep = given ? (raw.keep ?? []) : standard.keep
        out.keep = keep.contains { $0 == "middle" || $0 == "bottom" } ? ["middle", "bottom"] : []
        return out
    }

    /// Last `decode` result: every sidebar row decodes the same preference on each sidebar render
    /// (a JSON parse per row), so the rows share one parse until the preference changes.
    @MainActor private static var lastDecoded: (json: String, layout: SidebarRowLayout)?

    @MainActor static func decodeCached(_ json: String) -> SidebarRowLayout {
        if let last = lastDecoded, last.json == json { return last.layout }
        let layout = decode(json)
        lastDecoded = (json, layout)
        return layout
    }

    var json: String { self == Self.standard ? "" : PrefJSON.encode(self) }

    private struct Partial: Decodable {
        var top: [String]?, middle: [String]?, bottom: [String]?, hidden: [String]?, keep: [String]?
        subscript(_ l: String) -> [String]? { switch l { case "top": top; case "middle": middle; case "bottom": bottom; default: hidden } }
    }

    /// Ligne et index d'un jeton (par clé : id, ou « spacer-N » pour le N-ième espaceur de la ligne).
    func locate(_ key: String) -> (line: String, index: Int)? {
        for l in Self.lines {
            var spacers = 0
            for (i, t) in self[line: l].enumerated() {
                let k = Self.id(t) == "spacer" ? "spacer-\(l)-\(spacers)" : Self.id(t)
                if Self.id(t) == "spacer" { spacers += 1 }
                if k == key { return (l, i) }
            }
        }
        return nil
    }

    /// `GL` : déplace un jeton (le titre ne se cache pas ; un espaceur caché disparaît).
    mutating func move(_ key: String, to line: String, index: Int? = nil) {
        guard let (from, i) = locate(key) else {
            if key == "spacer-new", line != "hidden" { self[line: line].insert("spacer", at: min(index ?? self[line: line].count, self[line: line].count)) }
            return
        }
        let token = self[line: from][i]
        if Self.id(token) == "title" && line == "hidden" { return }
        self[line: from].remove(at: i)
        if Self.id(token) == "spacer" && line == "hidden" { return }
        let at = min(index ?? self[line: line].count, self[line: line].count)
        self[line: line].insert(token, at: at)
    }

    /// `KL` : change la forme d'un jeton.
    mutating func setForm(_ id: String, _ form: String) {
        for l in Self.lines {
            self[line: l] = self[line: l].map { Self.id($0) == id && (Self.forms[id] ?? []).contains(form) ? "\(id):\(form)" : $0 }
        }
    }
}

/// Données d'une carte : chaque jeton reçoit sa vue, ou rien quand il n'a pas de contenu.
struct SidebarCardContent {
    var projectIcon: AnyView
    /// nil: not shown, with its icon (with a single project, its name on every row says nothing).
    var projectName: String?
    var title: (_ wrap: Bool) -> AnyView
    /// Machine name, nil when only one machine is connected (then the token draws nothing).
    var environment: String?
    var branch: String?
    var terminals: Int = 0
    var pullRequest: String?
    var issues: Int = 0
    var agent: AnyView?
    var subagents: Int = 0
    var time: AnyView
}

/// Rendu des lignes d'une carte selon la mise en page (`YL` : sans hauteur fixe, une ligne
/// Middle / Bottom sans contenu disparaît et son logo de provider rejoint la ligne du titre).
struct SidebarCardLines: View {
    @Environment(\.appFonts) private var fonts
    @Environment(\.colorScheme) private var scheme
    let layout: SidebarRowLayout
    let content: SidebarCardContent

    private func hasContent(_ token: String) -> Bool {
        switch SidebarRowLayout.id(token) {
        case "projectIcon", "projectName": content.projectName != nil
        case "environment": content.environment != nil
        case "branch": (content.branch ?? "").isEmpty == false
        case "terminals": content.terminals > 0
        case "pullRequest": content.pullRequest != nil
        case "issues": content.issues > 0
        case "agents": content.agent != nil
        case "subagents": content.subagents > 0
        case "spacer": false
        default: true
        }
    }

    private var resolved: [(String, [String])] {
        let titleLine = ["top", "middle", "bottom"].first { l in layout[line: l].contains { SidebarRowLayout.id($0) == "title" } } ?? "middle"
        let collapsed = ["middle", "bottom"].filter { l in
            let tokens = layout[line: l]
            let kept = layout.keep.contains(l) && !tokens.isEmpty
            return l != titleLine && !kept && !tokens.contains { SidebarRowLayout.id($0) != "agents" && hasContent($0) }
        }
        let movedAgents = collapsed.flatMap { layout[line: $0].filter { SidebarRowLayout.id($0) == "agents" } }
        return ["top", "middle", "bottom"].compactMap { l in
            if collapsed.contains(l) { return nil }
            let tokens = l == titleLine ? layout[line: l] + movedAgents : layout[line: l]
            if tokens.isEmpty && !layout.keep.contains(l) { return nil }
            return (l, tokens)
        }
    }

    var body: some View {
        let lines = resolved
        VStack(alignment: .leading, spacing: lines.count > 2 ? 5 : 2) {
            ForEach(lines, id: \.0) { line, tokens in
                HStack(spacing: 6) {
                    ForEach(Array(tokens.enumerated()), id: \.offset) { i, token in
                        tokenView(token, afterProjectName: content.projectName != nil && i > 0 && SidebarRowLayout.id(tokens[i - 1]) == "projectName")
                    }
                    if !tokens.contains(where: { SidebarRowLayout.id($0) == "spacer" }) { Spacer(minLength: 0) }
                }
                .frame(minHeight: line == "top" ? 20 : 18)
            }
        }
    }

    @ViewBuilder
    private func tokenView(_ token: String, afterProjectName: Bool) -> some View {
        let muted = FStyle.textMuted(scheme)
        switch SidebarRowLayout.id(token) {
        case "projectIcon": if content.projectName != nil { content.projectIcon }
        case "projectName": if let name = content.projectName { Text(name).textFont(12).foregroundStyle(muted).lineLimit(1) }
        case "title": content.title(SidebarRowLayout.form(token) == "wrap" || (token == "title" && fonts.wrapsListTitles))
        case "environment":
            if let env = content.environment {
                if afterProjectName && SidebarRowLayout.form(token) != "compact" {
                    // Suffix of the project name: "fondation · Studio".
                    Text("· \(env)").textFont(12).foregroundStyle(muted).lineLimit(1).layoutPriority(-1).help(env)
                } else {
                    HStack(spacing: 6) {
                        FIcon(name: .laptop, size: 12, color: muted)
                        if SidebarRowLayout.form(token) != "compact" { Text(env).textFont(12).foregroundStyle(muted).lineLimit(1) }
                    }
                    .help(env)
                }
            }
        case "branch":
            if let b = content.branch, !b.isEmpty {
                HStack(spacing: 4) {
                    FIcon(name: .branch, size: 11, color: muted)
                    if SidebarRowLayout.form(token) != "compact" { Text(b).textFont(12).foregroundStyle(muted).lineLimit(1) }
                }
                .help(b)
            }
        case "terminals":
            if content.terminals > 0 { counter(.squareTerminal, content.terminals, "Running terminals") }
        case "pullRequest":
            if let pr = content.pullRequest {
                HStack(spacing: 3) { FIcon(name: .gitPullRequest, size: 11, color: muted); Text(pr).textFont(12).foregroundStyle(muted).lineLimit(1).fixedSize() }
            }
        case "issues":
            if content.issues > 0 { counter(.issues, content.issues, "Linked issues") }
        case "agents":
            if let a = content.agent { a }
        case "subagents":
            if content.subagents > 0 { counter(.bot, content.subagents, "Running subagents") }
        case "time": content.time
        case "spacer": Spacer(minLength: 6)
        default: EmptyView()
        }
    }

    private func counter(_ icon: FIconName, _ n: Int, _ help: String) -> some View {
        HStack(spacing: 3) {
            FIcon(name: icon, size: 11, color: FStyle.textMuted(scheme))
            Text("\(n)").textFont(12).foregroundStyle(FStyle.textMuted(scheme))
        }
        .help(help)
    }
}
