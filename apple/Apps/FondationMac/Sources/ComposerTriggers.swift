import AppKit
import FondationKit
import Observation
import QuickLook
import SwiftUI

// Menus et comportements du composer T3 (ChatComposer, ComposerCommandMenu, QueuedRunsControl,
// ComposerStashBadge, ComposerAttachmentStrip). Logique pure + vues ; le câblage est dans FondationMacApp.swift.
//
// 1. ComposerTrigger*      : déclencheurs `@` fichiers, `/` commandes, `$` skills, `#` pull requests.
// 2. QueuedMessage*        : file des follow-ups pendant un tour (Queue ou Steer).
// 3. StashStore/StashBadge : ⌘S met le prompt de côté, tiroir Restore / Delete.
// 4. AttachmentStrip       : vignettes d'images et lignes de fichiers, Preview (QuickLook) et Remove.
// 5. ComposerAttachedDrawer: tiroir T3 accroché au-dessus du composer (menu, stash) et file au-dessus.
// 6. Icônes                : lucide (trait) et icônes de fichiers de T3 (pierre, remplies).
//
// Variables de debug (captures de parité) :
//   FONDATION_COMPOSER_TEXT="@"            préremplit le composer (ouvre le menu du déclencheur)
//   FONDATION_COMPOSER_STASH="a|b"         stash en mémoire (rien n'est persisté)
//   FONDATION_OPEN_MENU=stash              tiroir du stash ouvert au démarrage
//   FONDATION_COMPOSER_QUEUE="a|b"         file en mémoire pour FONDATION_THREAD
//   FONDATION_COMPOSER_ATTACH="/p/a.png|/p/b.pdf"  pièces jointes de démonstration (fichiers locaux)
//   FONDATION_COMPOSER_PRS="12:Titre:open|9:Autre:merged"  pull requests de démonstration pour `#`

enum ComposerDebug {
    static let env = ProcessInfo.processInfo.environment
    static var text: String? { env["FONDATION_COMPOSER_TEXT"] }
    static func list(_ key: String) -> [String]? {
        guard let raw = env[key], !raw.isEmpty else { return nil }
        return raw.split(separator: "|").map(String.init)
    }
    /// Pièces jointes de démonstration : AssetRef dont le hash est le chemin local (aperçu sans daemon).
    static var attachments: [AssetRef] {
        (list("FONDATION_COMPOSER_ATTACH") ?? []).compactMap { path in
            let url = URL(fileURLWithPath: path)
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value ?? 0
            let ext = url.pathExtension.lowercased()
            let mime = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
                        "heic": "image/heic", "webp": "image/webp", "pdf": "application/pdf",
                        "mp4": "video/mp4", "mov": "video/quicktime"][ext] ?? "application/octet-stream"
            let json = #"{"hash_blake3":"local:\#(path)","filename":"\#(url.lastPathComponent)","mime":"\#(mime)","size_bytes":\#(size)}"#
            return try? JSONDecoder().decode(AssetRef.self, from: Data(json.utf8))
        }
    }
    static func localPath(_ a: AssetRef) -> String? {
        a.hashBlake3.hasPrefix("local:") ? String(a.hashBlake3.dropFirst(6)) : nil
    }
}

// MARK: - 1. Déclencheurs

enum ComposerTriggerKind: Character, CaseIterable, Sendable {
    case mention = "@"
    case command = "/"
    case skill = "$"
    case pullRequest = "#"
    /// "```" en début de ligne : choix du langage du bloc de code (T3 : "Search languages").
    case codeLanguage = "`"

    /// Titre du menu, repris de T3 (libellé d'accessibilité de la liste).
    var menuTitle: String {
        switch self {
        case .mention: return "Files and folders"
        case .command: return "Commands"
        case .skill: return "Skills"
        case .pullRequest: return "Pull requests"
        case .codeLanguage: return "Search languages"
        }
    }

    /// Texte de liste vide (T3 : ComposerCommandMenu, emptyStateText).
    var emptyText: String {
        switch self {
        case .mention: return "No matching files or folders."
        case .command: return "No matching command."
        case .skill: return "No skills found. Try / to browse provider commands."
        case .pullRequest: return "No matching pull requests."
        case .codeLanguage: return "No matching language."
        }
    }

    var loadingText: String {
        switch self {
        case .mention: return "Searching workspace files..."
        case .command, .skill: return "Searching workspace skills..."
        case .pullRequest: return "Finding pull request..."
        case .codeLanguage: return ""
        }
    }

    /// `#` sans pull request disponible (projet sans dépôt GitHub).
    static let pullRequestsUnavailable = "Pull requests are not available for this project."
}

/// Déclencheur actif : le jeton `@quer` qui finit au curseur.
struct ComposerTrigger: Equatable, Sendable {
    let kind: ComposerTriggerKind
    /// Texte après le caractère déclencheur (sans lui).
    let query: String
    /// Plage du jeton complet (caractère déclencheur inclus) dans le texte.
    let range: Range<String.Index>

    /// Clé stable : sert à ne pas rouvrir un menu fermé par Échap tant que le jeton ne change pas.
    func key(in text: String) -> String {
        "\(kind.rawValue)|\(text.distance(from: text.startIndex, to: range.lowerBound))|\(query)"
    }

    /// Détecte le déclencheur dont le jeton se termine au curseur (fin du texte par défaut :
    /// le TextField SwiftUI n'expose pas la sélection).
    ///
    /// Règles T3 : le jeton commence en début de texte ou après un blanc ; `/` seulement en début
    /// de ligne (pas de faux positif sur un chemin) ; aucun blanc dans la requête.
    static func detect(in text: String, cursor: String.Index? = nil) -> ComposerTrigger? {
        let end = cursor ?? text.endIndex
        guard end > text.startIndex else { return nil }
        var start = end
        while start > text.startIndex {
            let prev = text.index(before: start)
            if text[prev].isWhitespace { break }
            start = prev
        }
        guard start < end, let kind = ComposerTriggerKind(rawValue: text[start]) else { return nil }
        if kind == .codeLanguage {
            // Bloc de code : "```" puis le début du langage, en début de ligne.
            let token = text[start..<end]
            guard token.hasPrefix("```"), !token.dropFirst(3).contains("`") else { return nil }
            if start > text.startIndex, text[text.index(before: start)] != "\n" { return nil }
            return ComposerTrigger(kind: kind, query: String(token.dropFirst(3)), range: start..<end)
        }
        let query = String(text[text.index(after: start)..<end])
        // Un second déclencheur identique dans la requête (ex. "##", "$$") n'est pas un jeton.
        if query.contains(kind.rawValue), kind != .mention { return nil }
        if kind == .command, start > text.startIndex, text[text.index(before: start)] != "\n" { return nil }
        return ComposerTrigger(kind: kind, query: query, range: start..<end)
    }
}

/// Commandes `/` natives de T3 (+ /compact, /fork, /settle déjà gérées par l'app).
enum ComposerBuiltinCommand: String, CaseIterable, Identifiable, Sendable {
    case model, side, btw, clear, compact, fork, settle

    var id: String { rawValue }
    var token: String { "/" + rawValue }

    var summary: String {
        switch self {
        case .model: return "Switch response model for this thread"
        case .side: return "Ask a side question in a new side chat"
        case .btw: return "Same as /side"
        case .clear: return "Start a fresh session"
        case .compact: return "Compact the conversation to free context"
        case .fork: return "Fork this thread into a new one"
        case .settle: return "Settle this thread"
        }
    }

    /// Vrai : la commande attend une question (`/side <question>`), on insère le jeton et on laisse taper.
    /// Faux : la commande s'exécute dès la sélection.
    var takesArgument: Bool { self == .side || self == .btw }

    /// Lit un prompt soumis : `/side Pourquoi ?` donne `(.side, "Pourquoi ?")`.
    static func parse(_ text: String) -> (command: ComposerBuiltinCommand, argument: String)? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("/") else { return nil }
        let head = t.prefix { !$0.isWhitespace }
        guard let cmd = ComposerBuiltinCommand(rawValue: String(head.dropFirst()).lowercased()) else { return nil }
        let arg = t.dropFirst(head.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return (cmd, arg)
    }
}

/// Source d'un skill (badge T3 : icône + "Personal Skill", "Project Skill"…).
enum SkillSourceKind: String, Sendable, Hashable {
    case app, repo, project, personal, system, other

    init(scope: String) { self = SkillSourceKind(rawValue: scope) ?? .other }

    var label: String {
        switch self {
        case .app: return "App"
        case .repo: return "Repo"
        case .project: return "Project"
        case .personal: return "Personal"
        case .system: return "System"
        case .other: return "Provider"
        }
    }
    var skillLabel: String { label + " Skill" }
    /// En-tête de groupe du menu `$` quand la requête est vide (nil : pas d'en-tête avant cette ligne).
    static func groupHeader(_ items: [ComposerTriggerItem], at i: Int, query: String) -> String? {
        guard query.isEmpty, items.indices.contains(i), let b = items[i].badge, items[i].kind == .skill else { return nil }
        if i > 0, items[i - 1].badge == b { return nil }
        return b.label
    }
    /// Icône lucide de T3 (sw : blocks, folder, user-round, settings, package).
    var icon: String {
        switch self {
        case .app: return "blocks"
        case .repo, .project: return "folder"
        case .personal: return "user-round"
        case .system: return "settings"
        case .other: return "package"
        }
    }
}

/// Icône de tête d'une ligne de menu.
enum ComposerItemGlyph: Hashable, Sendable {
    case none
    /// Icône de fichier T3 (jeton pierre : markdown, rust…) ou dossier.
    case file(String)
    case folder
    /// État de pull request (open, draft, closed, merged).
    case pullRequest(String)
}

/// Ligne d'un menu de déclencheur.
struct ComposerTriggerItem: Identifiable, Hashable, Sendable {
    enum Action: Hashable, Sendable {
        /// Remplace le jeton par ce texte.
        case insert(String)
        /// Retire le jeton et laisse l'hôte exécuter la commande.
        case builtin(ComposerBuiltinCommand)
    }

    let id: String
    let kind: ComposerTriggerKind
    /// Libellé principal (12 px medium).
    let title: String
    /// Préfixe secondaire du libellé (T3 : "/skill:" dans le menu `/`).
    var titlePrefix: String?
    /// Description ou dossier parent (12 px secondaire).
    var subtitle: String?
    var glyph: ComposerItemGlyph = .none
    /// Badge de source à droite (skills).
    var badge: SkillSourceKind?
    let action: Action
    /// Fichier d'instructions ("View instructions") pour les skills et commandes.
    var instructionsPath: String?
}

/// Sources de données des menus (remplies par le contrôleur, injectables en test).
struct ComposerTriggerSources: Sendable {
    var paths: [ProjectPathEntry] = []
    var catalog = ComposerCatalog()
    var pullRequests: [PullRequestSummary] = []
    var showSkillsInSlashMenu = true
}

enum ComposerTriggerPrefs {
    /// Montrer les skills dans le menu `/` (réglage T3 "skills shown if setting is on").
    static let showSkillsInSlashMenu = "pref.chat.showSkillsInSlashMenu"
}

enum ComposerTriggerLogic {
    static let maxItems = 200

    /// Score flou : nom exact > préfixe > sous-chaîne du nom > sous-chaîne > sous-séquence. `nil` = exclu.
    static func score(_ candidate: String, query: String) -> Int? {
        let q = query.lowercased()
        if q.isEmpty { return 0 }
        let c = candidate.lowercased()
        let name = c.split(separator: "/").last.map(String.init) ?? c
        if name == q { return 1000 }
        if name.hasPrefix(q) { return 800 - c.count / 10 }
        if name.contains(q) { return 600 - c.count / 10 }
        if c.contains(q) { return 400 - c.count / 10 }
        var it = c.makeIterator()
        for ch in q {
            var found = false
            while let x = it.next() { if x == ch { found = true; break } }
            if !found { return nil }
        }
        return 200 - c.count / 10
    }

    private static func ranked(_ items: [(ComposerTriggerItem, String)], query: String) -> [ComposerTriggerItem] {
        items.enumerated()
            .compactMap { idx, pair -> (Int, Int, ComposerTriggerItem)? in
                score(pair.1, query: query).map { ($0, idx, pair.0) }
            }
            .sorted { ($0.0, -$0.1) > ($1.0, -$1.1) }
            .prefix(maxItems)
            .map(\.2)
    }

    /// Lignes filtrées pour un déclencheur. Ordre d'origine si la requête est vide, rang flou sinon.
    static func items(for trigger: ComposerTrigger, sources: ComposerTriggerSources) -> [ComposerTriggerItem] {
        let q = trigger.query
        switch trigger.kind {
        case .mention:
            let rows = sources.paths.map { p -> (ComposerTriggerItem, String) in
                let name = p.path.split(separator: "/").last.map(String.init) ?? p.path
                let parent = p.path.contains("/") ? String(p.path.dropLast(name.count + 1)) : nil
                return (ComposerTriggerItem(
                    id: "path:\(p.kind):\(p.path)",
                    kind: .mention,
                    title: name,
                    subtitle: parent,
                    glyph: p.isDirectory ? .folder : .file(FileIconToken.token(for: name)),
                    action: .insert("@" + p.path + (p.isDirectory ? "/" : "") + " ")
                ), p.path)
            }
            return ranked(rows, query: q)

        case .skill:
            let rows = sources.catalog.skills.map { s in
                (ComposerTriggerItem(
                    id: "skill:\(s.scope):\(s.name)",
                    kind: .skill,
                    title: s.name,
                    subtitle: s.description.isEmpty ? nil : s.description,
                    badge: SkillSourceKind(scope: s.scope),
                    action: .insert("$" + s.name + " "),
                    instructionsPath: s.path
                ), s.name)
            }
            // T3 : sans requête, les skills sont regroupés par source (App, Personal, Project, Provider, Repo, System).
            if q.isEmpty {
                // Plafond par groupe : 500 skills personnels ne masquent pas les skills du projet.
                var perGroup: [String: Int] = [:]
                return rows.enumerated()
                    .sorted { ($0.element.0.badge?.label ?? "", $0.offset) < ($1.element.0.badge?.label ?? "", $1.offset) }
                    .map(\.element.0)
                    .filter { item in
                        let k = item.badge?.label ?? ""
                        perGroup[k, default: 0] += 1
                        return perGroup[k, default: 0] <= maxItems
                    }
            }
            return ranked(rows, query: q)

        case .command:
            var rows: [(ComposerTriggerItem, String)] = ComposerBuiltinCommand.allCases.map { c in
                (ComposerTriggerItem(
                    id: "slash:" + c.rawValue,
                    kind: .command,
                    title: c.token,
                    subtitle: c.summary,
                    action: c.takesArgument ? .insert(c.token + " ") : .builtin(c)
                ), c.rawValue)
            }
            rows += sources.catalog.commands.map { c in
                (ComposerTriggerItem(
                    id: "provider-slash-command:\(c.scope):\(c.name)",
                    kind: .command,
                    title: "/" + c.name,
                    subtitle: c.description.isEmpty ? nil : c.description,
                    action: .insert("/" + c.name + " "),
                    instructionsPath: c.path
                ), c.name)
            }
            if sources.showSkillsInSlashMenu {
                rows += sources.catalog.skills.map { s in
                    (ComposerTriggerItem(
                        id: "skill:\(s.scope):\(s.name)",
                        kind: .command,
                        title: s.name,
                        titlePrefix: "/skill:",
                        subtitle: s.description.isEmpty ? nil : s.description,
                        action: .insert("$" + s.name + " "),
                        instructionsPath: s.path
                    ), s.name)
                }
            }
            return ranked(rows, query: q)

        case .pullRequest:
            let rows = sources.pullRequests.map { pr in
                (ComposerTriggerItem(
                    id: "pull-request:\(pr.number)",
                    kind: .pullRequest,
                    title: "#\(pr.number)",
                    subtitle: pr.title,
                    glyph: .pullRequest(pr.isDraft ? "draft" : pr.state.lowercased()),
                    action: .insert("#\(pr.number) ")
                ), "\(pr.number) \(pr.title)")
            }
            if q.allSatisfy(\.isNumber), !q.isEmpty {
                // Numéro tapé : préfixe exact d'abord.
                let exact = rows.filter { String($0.0.title.dropFirst()).hasPrefix(q) }.map(\.0)
                return Array(exact.prefix(maxItems))
            }
            return ranked(rows, query: q)

        case .codeLanguage:
            let rows = codeLanguages.map { lang in
                (ComposerTriggerItem(
                    id: "code-language:\(lang.id)",
                    kind: .codeLanguage,
                    title: lang.title,
                    subtitle: lang.id,
                    action: .insert("```" + lang.id + "\n")
                ), lang.title + " " + lang.id)
            }
            return ranked(rows, query: q)
        }
    }

    /// Langages proposés par le sélecteur de bloc de code (identifiants Shiki de T3).
    static let codeLanguages: [(id: String, title: String)] = [
        ("text", "Plain text"), ("bash", "Bash"), ("c", "C"), ("cpp", "C++"), ("csharp", "C#"),
        ("css", "CSS"), ("diff", "Diff"), ("dockerfile", "Dockerfile"), ("go", "Go"), ("html", "HTML"),
        ("java", "Java"), ("javascript", "JavaScript"), ("json", "JSON"), ("jsx", "JSX"), ("kotlin", "Kotlin"),
        ("markdown", "Markdown"), ("objective-c", "Objective-C"), ("php", "PHP"), ("python", "Python"),
        ("ruby", "Ruby"), ("rust", "Rust"), ("scss", "SCSS"), ("shell", "Shell"), ("sql", "SQL"),
        ("swift", "Swift"), ("toml", "TOML"), ("tsx", "TSX"), ("typescript", "TypeScript"), ("xml", "XML"),
        ("yaml", "YAML"), ("zsh", "Zsh"),
    ]

    /// Applique une sélection : remplace le jeton du déclencheur par l'insertion,
    /// ou le retire pour une commande native exécutée tout de suite.
    static func apply(_ item: ComposerTriggerItem, to text: String, trigger: ComposerTrigger) -> String {
        guard trigger.range.upperBound <= text.endIndex,
              text[trigger.range].first == trigger.kind.rawValue else { return text }
        var out = text
        switch item.action {
        case .insert(let s):
            // Évite un double blanc si le texte continue déjà par un blanc.
            var insertion = s
            if insertion.hasSuffix(" "), trigger.range.upperBound < text.endIndex,
               text[trigger.range.upperBound].isWhitespace {
                insertion.removeLast()
            }
            out.replaceSubrange(trigger.range, with: insertion)
        case .builtin:
            out.replaceSubrange(trigger.range, with: "")
            out = out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : out
        }
        return out
    }

    /// Variante sans déclencheur précalculé (détection à la fin du texte).
    static func apply(_ item: ComposerTriggerItem, to text: String) -> String {
        guard let t = ComposerTrigger.detect(in: text) else { return text }
        return apply(item, to: text, trigger: t)
    }
}

/// État du menu de déclencheur : détection, chargement des sources, surlignage, Échap.
@MainActor
@Observable
final class ComposerTriggerController {
    private(set) var trigger: ComposerTrigger?
    private(set) var items: [ComposerTriggerItem] = []
    private(set) var isLoading = false
    /// Vrai une fois les pull requests chargées au moins une fois pour ce projet.
    private(set) var pullRequestsLoaded = false
    var highlighted = 0
    private(set) var sources = ComposerTriggerSources()

    @ObservationIgnored private var dismissedKey: String?
    @ObservationIgnored private var lastText = ""
    @ObservationIgnored private var catalogProjectId: String??
    @ObservationIgnored private var prProjectId: String?
    @ObservationIgnored private var pathTask: Task<Void, Never>?
    @ObservationIgnored private weak var store: FondationStoreViewModel?
    @ObservationIgnored private var projectId: String?

    init() {}

    var isOpen: Bool { trigger != nil }

    var highlightedItem: ComposerTriggerItem? {
        items.indices.contains(highlighted) ? items[highlighted] : nil
    }

    /// Texte affiché quand la liste est vide.
    var placeholderText: String? {
        guard let t = trigger, items.isEmpty else { return nil }
        if isLoading { return t.kind.loadingText }
        if t.kind == .pullRequest, sources.pullRequests.isEmpty, t.query.isEmpty || pullRequestsLoaded {
            return ComposerTriggerKind.pullRequestsUnavailable
        }
        return t.kind.emptyText
    }

    /// À appeler à chaque changement du texte (`.onChange(of: promptText)`).
    func update(text: String, store: FondationStoreViewModel, projectId: String?) {
        self.store = store
        if self.projectId != projectId {
            self.projectId = projectId
            sources.paths = []
            prProjectId = nil
            pullRequestsLoaded = false
        }
        lastText = text
        // Simple mode (PLAN 2.3): no skills in the / menu; the setting applies again in advanced mode.
        sources.showSkillsInSlashMenu = UIMode.isAdvanced
            && UserDefaults.standard.object(forKey: ComposerTriggerPrefs.showSkillsInSlashMenu) as? Bool ?? true

        guard let t = ComposerTrigger.detect(in: text), t.key(in: text) != dismissedKey else {
            close()
            return
        }
        if dismissedKey != nil, t.key(in: text) != dismissedKey { dismissedKey = nil }
        let kindChanged = trigger?.kind != t.kind
        trigger = t
        if kindChanged { highlighted = 0 }
        refreshItems()
        load(for: t)
    }

    private func refreshItems() {
        guard let t = trigger else { items = []; return }
        let previous = highlightedItem?.id
        items = ComposerTriggerLogic.items(for: t, sources: sources)
        if let previous, let i = items.firstIndex(where: { $0.id == previous }) {
            highlighted = i
        } else {
            highlighted = min(highlighted, max(items.count - 1, 0))
        }
    }

    private static var debugPullRequests: [PullRequestSummary]? {
        guard let rows = ComposerDebug.list("FONDATION_COMPOSER_PRS") else { return nil }
        return rows.compactMap { row in
            let p = row.split(separator: ":", maxSplits: 2).map(String.init)
            guard p.count >= 2, let n = Int(p[0]) else { return nil }
            let state = p.count > 2 ? p[2] : "open"
            let json = #"{"number":\#(n),"title":"\#(p[1])","url":"https://example.invalid/\#(n)","state":"\#(state == "draft" ? "open" : state)","author":"demo","head_ref":"feature/\#(n)","base_ref":"main","is_draft":\#(state == "draft"),"additions":0,"deletions":0,"updated_at":"2026-12-12T00:00:00Z"}"#
            return try? JSONDecoder().decode(PullRequestSummary.self, from: Data(json.utf8))
        }
    }

    private func load(for t: ComposerTrigger) {
        if t.kind == .pullRequest, let demo = Self.debugPullRequests {
            sources.pullRequests = demo
            pullRequestsLoaded = true
            refreshItems()
            return
        }
        guard let store else { return }
        let pid = projectId
        switch t.kind {
        case .codeLanguage:
            return
        case .mention:
            guard let pid else { return }
            pathTask?.cancel()
            isLoading = sources.paths.isEmpty
            let query = t.query
            pathTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                if Task.isCancelled { return }
                let paths = await store.fetchProjectPaths(projectId: pid, query: query, limit: 80)
                guard let self, !Task.isCancelled else { return }
                self.sources.paths = paths
                self.isLoading = false
                self.refreshItems()
            }
        case .command, .skill:
            if let loaded = catalogProjectId, loaded == pid { return }
            catalogProjectId = .some(pid)
            isLoading = sources.catalog.skills.isEmpty && sources.catalog.commands.isEmpty
            Task { [weak self] in
                let cat = await store.fetchComposerCatalog(projectId: pid)
                guard let self else { return }
                self.sources.catalog = cat
                self.isLoading = false
                self.refreshItems()
            }
        case .pullRequest:
            sources.pullRequests = store.pullRequests
            guard let pid, prProjectId != pid else { return }
            prProjectId = pid
            isLoading = store.pullRequests.isEmpty
            Task { [weak self] in
                await store.refreshPullRequestsAndIssues(projectId: pid)
                guard let self else { return }
                self.sources.pullRequests = store.pullRequests
                self.pullRequestsLoaded = true
                self.isLoading = false
                self.refreshItems()
            }
        }
    }

    /// Force un rechargement du catalogue (après ajout d'un skill par exemple).
    func invalidateCatalog() { catalogProjectId = nil }

    func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        highlighted = (highlighted + delta + items.count) % items.count
    }

    /// Échap : ferme jusqu'à ce que le jeton change.
    func dismiss() {
        if let t = trigger { dismissedKey = t.key(in: lastText) }
        close()
    }

    private func close() {
        trigger = nil
        items = []
        isLoading = false
        highlighted = 0
        pathTask?.cancel()
    }

    /// Applique l'élément (surligné par défaut) au texte. Renvoie la commande native à exécuter, s'il y en a une.
    @discardableResult
    func accept(_ item: ComposerTriggerItem? = nil, text: inout String) -> ComposerBuiltinCommand? {
        guard let t = trigger, let item = item ?? highlightedItem else { return nil }
        text = ComposerTriggerLogic.apply(item, to: text, trigger: t)
        close()
        if case .builtin(let c) = item.action { return c }
        return nil
    }
}

/// Couleurs du tiroir accroché au composer (T3 : chat-composer-attached-surface, mesures 1871 x 1113).
enum ComposerDrawerStyle {
    /// Fond verre : surface-raised à 80 % (#101010 mesuré sur noir).
    static func surface(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0x101010) : T3.hex(0xFFFFFF, 0.92) }
    /// Contour : blanc 5 % (sombre), noir 8 % (clair).
    static func outline(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.08) }
    /// Ligne active : accent blanc 4 %.
    static func highlight(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.04) }
    static func text(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xF5F5F5) : T3.hex(0x0A0A0A) }
    static func secondary(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xA1A1A1) : T3.hex(0x737373) }
    /// Retrait latéral du tiroir par rapport au composer (`--chat-composer-drawer-inset`).
    static let inset: CGFloat = 21
    /// Partie glissée sous le composer (`--chat-composer-attachment-overlap` = 1rem + 1px).
    static let overlap: CGFloat = 17
}

/// Fond du tiroir : coins hauts 16, contour fondu en bas, ombre portée T3.
struct ComposerDrawerSurface: View {
    @Environment(\.colorScheme) private var scheme
    var topRadius: CGFloat = 16

    var body: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: topRadius, bottomLeadingRadius: 0,
                                           bottomTrailingRadius: 0, topTrailingRadius: topRadius, style: .continuous)
        shape.fill(ComposerDrawerStyle.surface(scheme))
            .overlay(
                shape.strokeBorder(ComposerDrawerStyle.outline(scheme), lineWidth: 1)
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.7),
                                                 .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            )
            .shadow(color: .black.opacity(scheme == .dark ? 0.75 : 0.18), radius: 16, y: 14)
    }
}

/// Liste filtrée du déclencheur (ComposerCommandMenu de T3), à poser dans le tiroir accroché au composer.
struct ComposerTriggerMenu: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var controller: ComposerTriggerController
    let onSelect: (ComposerTriggerItem) -> Void
    var onViewInstructions: ((String) -> Void)?
    /// Faux : appelé depuis l'intérieur du composer alors que le tiroir est installé (ne rien dessiner).
    var attached = false

    var body: some View {
        if let trigger = controller.trigger, attached || !ComposerDrawerRegistry.shared.installed {
            VStack(alignment: .leading, spacing: 0) {
                if let text = controller.placeholderText {
                    Text(text)
                        .font(.system(size: 12))
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)
                        .padding(.bottom, 13)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(controller.items.enumerated()), id: \.element.id) { idx, item in
                                    if let header = SkillSourceKind.groupHeader(controller.items, at: idx, query: trigger.query) {
                                        Text(header)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                                            .padding(.horizontal, 8)
                                            .frame(height: 24, alignment: .bottomLeading)
                                            .accessibilityAddTraits(.isHeader)
                                    }
                                    ComposerTriggerRow(item: item, triggerKind: trigger.kind,
                                                       highlighted: idx == controller.highlighted,
                                                       onSelect: { onSelect(item) },
                                                       onViewInstructions: onViewInstructions)
                                        .id(item.id)
                                        .onHover { if $0 { controller.highlighted = idx } }
                                }
                            }
                            .padding(8)
                        }
                        .scrollIndicators(.never)
                        .frame(height: min(288, CGFloat(controller.items.count) * rowHeight(trigger.kind) + 16
                                           + CGFloat(controller.items.indices.filter { SkillSourceKind.groupHeader(controller.items, at: $0, query: trigger.query) != nil }.count) * 24))
                        .onChange(of: controller.highlighted) { _, i in
                            guard controller.items.indices.contains(i) else { return }
                            proxy.scrollTo(controller.items[i].id)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(trigger.kind.menuTitle)
        }
    }

    private func rowHeight(_ k: ComposerTriggerKind) -> CGFloat { k == .skill ? 30 : 28 }
}

/// Ligne T3 : icône 16, libellé 12 medium (45 % max), description 12 secondaire, badge de source.
private struct ComposerTriggerRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: ComposerTriggerItem
    let triggerKind: ComposerTriggerKind
    let highlighted: Bool
    let onSelect: () -> Void
    var onViewInstructions: ((String) -> Void)?

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                glyph
                GeometryReader { geo in
                    HStack(spacing: 8) {
                        label
                            .frame(maxWidth: geo.size.width * 0.45, alignment: .leading)
                            .fixedSize(horizontal: labelFits(geo.size.width), vertical: false)
                        if let sub = item.subtitle {
                            Text(sub)
                                .font(.system(size: 12))
                                .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .help(sub)
                        } else {
                            Spacer(minLength: 0)
                        }
                        if let badge = item.badge {
                            SkillSourceBadge(kind: badge, showSkillSuffix: triggerKind == .skill)
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: triggerKind == .skill ? 30 : 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted ? ComposerDrawerStyle.highlight(scheme) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.titlePrefix.map { $0 + item.title } ?? item.title)
        .contextMenu {
            if let path = item.instructionsPath, let onViewInstructions {
                Button("View instructions") { onViewInstructions(path) }
            }
        }
    }

    private func labelFits(_ width: CGFloat) -> Bool {
        let s = (item.titlePrefix ?? "") + item.title
        return CGFloat(s.count) * 7 < width * 0.45
    }

    private var label: some View {
        (Text(item.titlePrefix ?? "").foregroundColor(ComposerDrawerStyle.secondary(scheme))
            + Text(item.title).foregroundColor(ComposerDrawerStyle.text(scheme)))
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    @ViewBuilder private var glyph: some View {
        switch item.glyph {
        case .none:
            EmptyView()
        case .folder:
            ComposerIcon(name: "folder", size: 16).foregroundStyle(ComposerDrawerStyle.secondary(scheme))
        case .file(let token):
            FileTypeIcon(token: token, size: 16)
        case .pullRequest(let state):
            let s = PullRequestStateStyle(state: state)
            ComposerIcon(name: s.icon, size: 16).foregroundStyle(s.color(scheme))
                .accessibilityLabel(s.label)
                .help(s.tooltipLead(number: String(item.title.drop { $0 == "#" })))
        }
    }
}

/// Badge "Personal Skill" (Badge variant="secondary", 18 px, rayon 4, icône 12 à 80 %).
struct SkillSourceBadge: View {
    @Environment(\.colorScheme) private var scheme
    let kind: SkillSourceKind
    var showSkillSuffix = true

    var body: some View {
        HStack(spacing: 4) {
            ComposerIcon(name: kind.icon, size: 12).opacity(0.8)
            Text(showSkillSuffix ? kind.skillLabel : kind.label)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(ComposerDrawerStyle.text(scheme))
        .padding(.horizontal, 3)
        .frame(height: 18)
        .background(scheme == .dark ? Color.white.opacity(0.03) : Color.black.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .fixedSize()
    }
}

/// États de pull request de T3 (icône + teinte : emerald, zinc, red, violet).
struct PullRequestStateStyle {
    let icon: String
    let label: String
    private let dark: UInt32
    private let light: UInt32

    init(state: String) {
        switch state {
        case "draft": icon = "git-pull-request-draft"; label = "Draft"; dark = 0xA1A1AA; light = 0x71717A
        case "closed": icon = "git-pull-request-closed"; label = "Closed"; dark = 0xFCA5A5; light = 0xDC2626
        case "merged": icon = "git-merge"; label = "Merged"; dark = 0xC4B5FD; light = 0x7C3AED
        default: icon = "git-pull-request"; label = "Open"; dark = 0x6EE7B7; light = 0x059669
        }
    }

    func color(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(dark, 0.9) : T3.hex(light) }

    /// Infobulle T3 d'une pull request : "PR #12 - Open", "PR #12 - Draft", "PR #12 - Closed", "PR #12 - Merged".
    func tooltipLead(number: String) -> String {
        switch label {
        case "Draft": "PR #\(number) - Draft"
        case "Closed": "PR #\(number) - Closed"
        case "Merged": "PR #\(number) - Merged"
        default: "PR #\(number) - Open"
        }
    }
}

extension View {
    /// Navigation clavier du menu : ↑↓ déplacent, Entrée/Tab insèrent, Échap ferme.
    /// Ne capture rien quand le menu est fermé ; ⌘↵ et ⇧↵ restent à l'hôte.
    /// Lit aussi `FONDATION_COMPOSER_TEXT` (debug) pour préremplir le composer au premier affichage.
    func composerTriggerKeys(
        _ controller: ComposerTriggerController,
        text: Binding<String>,
        onBuiltin: @escaping (ComposerBuiltinCommand) -> Void
    ) -> some View {
        onKeyPress(keys: [.upArrow, .downArrow, .return, .tab, .escape], phases: .down) { press in
            guard controller.isOpen else { return .ignored }
            switch press.key {
            case .upArrow:
                controller.move(-1)
                return .handled
            case .downArrow:
                controller.move(1)
                return .handled
            case .escape:
                controller.dismiss()
                return .handled
            case .return, .tab:
                if press.modifiers.contains(.command) || press.modifiers.contains(.shift) { return .ignored }
                guard controller.highlightedItem != nil else { return .ignored }
                var t = text.wrappedValue
                let cmd = controller.accept(text: &t)
                text.wrappedValue = t
                if let cmd { onBuiltin(cmd) }
                return .handled
            default:
                return .ignored
            }
        }
        .task {
            guard !ComposerDebugPrefill.done, let seed = ComposerDebug.text, text.wrappedValue.isEmpty else { return }
            ComposerDebugPrefill.done = true
            try? await Task.sleep(for: .milliseconds(600))
            text.wrappedValue = seed
        }
    }
}

@MainActor enum ComposerDebugPrefill { static var done = false }

// MARK: - 2. File des messages (Queue / Steer)

/// Comportement d'un follow-up envoyé pendant un tour (`pref.chat.followUpBehavior`).
enum FollowUpBehavior: String, Sendable {
    case steer, queue

    /// ⌘↵ (composer.sendAlternate) ou ⌘-clic : le comportement opposé pour un message.
    static func resolve(pref: String, alternate: Bool) -> FollowUpBehavior {
        let base = FollowUpBehavior(rawValue: pref) ?? .steer
        return alternate ? base.opposite : base
    }

    var opposite: FollowUpBehavior { self == .steer ? .queue : .steer }
    var buttonTitle: String { self == .steer ? "Steer message" : "Queue message" }
    var icon: String { self == .steer ? "arrow.turn.down.right" : "text.line.last.and.arrowtriangle.forward" }
}

struct QueuedMessage: Identifiable, Hashable, Sendable {
    /// Id du run en attente dans fondationd (`run_id`).
    let id: String
    let threadId: String
    var text: String
    var attachments: [AssetRef] = []
    var createdAt = Date()
}

/// File des follow-ups d'un thread, tenue par fondationd (routes `/api/threads/{id}/queue`,
/// crates/fondation-remote/src/turn_queue.rs) : la même file sur le Mac, l'iPhone et l'agent, qui
/// survit à un redémarrage de l'app. Le daemon envoie la tête de file à la fin de chaque tour ; après un
/// arrêt, un échec ou une limite d'usage, la file attend ("Queue paused") jusqu'à "Resume queue".
@MainActor
@Observable
final class QueuedMessagesStore {
    private(set) var queues: [String: [QueuedMessage]] = [:]
    /// Message en cours d'édition dans le composer ("Editing in the composer" / "Cancel").
    private(set) var editing: QueuedMessage?
    /// T3 `isHeld` : file en pause après un arrêt, un échec ou une limite d'usage.
    private(set) var held: Set<String> = []
    /// Dernière erreur de "Resume queue" (T3 "Could not resume queue").
    var resumeError: String?

    @ObservationIgnored private weak var store: FondationStoreViewModel?
    /// Debug : file de démonstration en mémoire, jamais envoyée au daemon.
    @ObservationIgnored private var ephemeral = false

    init() {
        if let demo = ComposerDebug.list("FONDATION_COMPOSER_QUEUE"),
           let tid = ComposerDebug.env["FONDATION_THREAD"] {
            ephemeral = true
            queues[tid] = demo.enumerated().map { i, t in
                QueuedMessage(id: "demo_\(i)", threadId: tid, text: t, createdAt: Date().addingTimeInterval(Double(i - demo.count) * 60))
            }
        }
    }

    func attach(_ store: FondationStoreViewModel) { self.store = store }

    func messages(for threadId: String?) -> [QueuedMessage] {
        guard let threadId else { return [] }
        return queues[threadId] ?? []
    }

    func isHeld(_ threadId: String?) -> Bool { threadId.map(held.contains) ?? false }

    /// Relit la file du thread dans le daemon (changement de thread, de compteur ou d'état du tour).
    func refresh(threadId: String) async {
        guard !ephemeral, let store, let q = await store.loadTurnQueue(threadId: threadId) else { return }
        let list = q.queued.map {
            QueuedMessage(id: $0.runId, threadId: threadId, text: $0.text, attachments: $0.attachments,
                          createdAt: Date(timeIntervalSince1970: TimeInterval($0.queuedAtMs) / 1000))
        }
        if queues[threadId] != list { queues[threadId] = list.isEmpty ? nil : list }
        if q.isHeld { held.insert(threadId) } else { held.remove(threadId) }
        if let e = editing, e.threadId == threadId, !list.contains(where: { $0.id == e.id }) { editing = nil }
    }

    func enqueue(threadId: String, text: String, attachments: [AssetRef] = []) {
        guard let store, !ephemeral else { return }
        Task {
            await store.queueTurn(threadId: threadId, text: text, attachments: attachments)
            await refresh(threadId: threadId)
        }
    }

    func remove(_ id: String) {
        guard let m = locate(id) else { return }
        queues[m.threadId]?.removeAll { $0.id == id }
        if editing?.id == id { editing = nil }
        guard let store, !ephemeral else { return }
        Task {
            _ = await store.removeQueuedTurn(threadId: m.threadId, runId: id)
            await refresh(threadId: m.threadId)
        }
    }

    func moveToFront(_ id: String) {
        guard let m = locate(id), let first = queues[m.threadId]?.first, first.id != id else { return }
        queues[m.threadId]?.removeAll { $0.id == id }
        queues[m.threadId]?.insert(m, at: 0)
        guard let store, !ephemeral else { return }
        Task {
            _ = await store.moveQueuedTurn(threadId: m.threadId, runId: id, beforeRunId: first.id)
            await refresh(threadId: m.threadId)
        }
    }

    /// Commence l'édition : l'hôte met `text` dans le composer.
    func beginEdit(_ id: String) -> QueuedMessage? {
        editing = locate(id)
        return editing
    }

    /// Valide l'édition (envoi du composer pendant l'édition) : le message garde sa place.
    /// Les pièces jointes ne peuvent qu'être retirées (le daemon garde celles qu'on lui renvoie).
    func commitEdit(text: String, attachments: [AssetRef]? = nil) {
        guard let e = editing else { return }
        editing = nil
        let keep = (attachments ?? e.attachments).filter { a in e.attachments.contains { $0.hashBlake3 == a.hashBlake3 } }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty && keep.isEmpty { remove(e.id); return }
        if let i = queues[e.threadId]?.firstIndex(where: { $0.id == e.id }) {
            queues[e.threadId]?[i].text = text
            queues[e.threadId]?[i].attachments = keep
        }
        guard let store, !ephemeral else { return }
        Task {
            _ = await store.editQueuedTurn(threadId: e.threadId, runId: e.id, text: text, keepAttachments: keep)
            await refresh(threadId: e.threadId)
        }
    }

    func cancelEdit() { editing = nil }

    /// "Send now" : tour immédiat si le thread est au repos, sinon réorientation du tour en cours (daemon).
    func sendNow(_ id: String, store: FondationStoreViewModel, isWorking: Bool) async {
        guard let m = locate(id), !ephemeral else { return }
        queues[m.threadId]?.removeAll { $0.id == id }
        if editing?.id == id { editing = nil }
        _ = await store.sendQueuedTurnNow(threadId: m.threadId, runId: id)
        await refresh(threadId: m.threadId)
    }

    /// Fin de tour : le daemon vide la file lui-même ; on relit seulement son état (pause éventuelle).
    func drainIfIdle(threadId: String, isWorking: Bool, store: FondationStoreViewModel) async {
        await refresh(threadId: threadId)
    }

    /// "Resume queue" d'une file en pause.
    func resume(threadId: String) async {
        guard let store else { return }
        resumeError = await store.resumeTurnQueue(threadId: threadId)
        await refresh(threadId: threadId)
    }

    /// Envoi depuis le composer pendant un tour, selon la préférence (⌘↵ = opposé).
    /// Renvoie le comportement appliqué.
    @discardableResult
    func submitFollowUp(
        text: String,
        attachments: [AssetRef],
        threadId: String,
        behavior: FollowUpBehavior,
        store: FondationStoreViewModel
    ) async -> FollowUpBehavior {
        // Le steer n'accepte pas de pièce jointe : on met en file.
        if behavior == .steer && attachments.isEmpty {
            await store.steerRun(threadId: threadId, text: text, declinePending: false)
            return .steer
        }
        self.store = self.store ?? store
        await store.queueTurn(threadId: threadId, text: text, attachments: attachments)
        await refresh(threadId: threadId)
        return .queue
    }

    private func locate(_ id: String) -> QueuedMessage? {
        for list in queues.values {
            if let m = list.first(where: { $0.id == id }) { return m }
        }
        return nil
    }
}

/// File visible au-dessus du composer (QueuedRunsControl de T3) : bulles en pointillés alignées à droite,
/// "Send now" (⌃↵ sur la tête), Edit (⌥↑ sur la dernière), Remove ; au-delà de 3, deux visibles + "Show all".
struct QueuedMessagesView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var queue: QueuedMessagesStore
    let threadId: String?
    let isWorking: Bool
    /// L'hôte met le texte et les pièces jointes dans le composer.
    let onEdit: (QueuedMessage) -> Void
    let onSendNow: (QueuedMessage) -> Void
    /// Faux : appelé depuis l'intérieur du composer alors que le tiroir est installé (ne rien dessiner).
    var attached = false
    @State private var expanded = false
    private let collapseAbove = 3

    var body: some View {
        let list = queue.messages(for: threadId)
        if !list.isEmpty, attached || !ComposerDrawerRegistry.shared.installed {
            let visible = list.count > collapseAbove && !expanded ? Array(list.prefix(2)) : list
            VStack(alignment: .trailing, spacing: 8) {
                if queue.isHeld(threadId), let tid = threadId {
                    // File en pause (arrêt, échec, limite d'usage) : rien ne part avant "Resume queue".
                    HStack(spacing: 8) {
                        Image(systemName: "pause.circle").font(.system(size: 12))
                        Text(queue.resumeError ?? "Queue paused").lineLimit(1)
                        Button("Resume queue") { Task { await queue.resume(threadId: tid) } }
                            .buttonStyle(QueueGhostButtonStyle())
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    .padding(.trailing, 4)
                }
                VStack(alignment: .trailing, spacing: 12) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { idx, m in
                        QueuedMessageRow(
                            message: m,
                            position: idx + 1,
                            total: list.count,
                            isHead: idx == 0,
                            isLast: m.id == list.last?.id,
                            isEditing: queue.editing?.id == m.id,
                            isWorking: isWorking,
                            onEdit: { if let e = queue.beginEdit(m.id) { onEdit(e) } },
                            onCancelEdit: { queue.cancelEdit() },
                            onSendNow: { onSendNow(m) },
                            onMoveToFront: { queue.moveToFront(m.id) },
                            onRemove: { queue.remove(m.id) }
                        )
                    }
                }
                if list.count > collapseAbove {
                    Button { expanded.toggle() } label: {
                        HStack(spacing: 4) {
                            Text(expanded ? "Show fewer" : "Show all \(list.count) queued")
                            ComposerIcon(name: "chevron-down", size: 14)
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.bottom, 16)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(list.count == 1 ? "1 queued message" : "\(list.count) queued messages")
        }
    }
}

private struct QueuedMessageRow: View {
    @Environment(\.colorScheme) private var scheme
    let message: QueuedMessage
    let position: Int
    let total: Int
    let isHead: Bool
    let isLast: Bool
    let isEditing: Bool
    let isWorking: Bool
    let onEdit: () -> Void
    let onCancelEdit: () -> Void
    let onSendNow: () -> Void
    let onMoveToFront: () -> Void
    let onRemove: () -> Void
    @State private var hover = false

    /// T3 QueuedRunsControl : une commande slash (hors /goal) ne s'injecte pas dans le tour en cours,
    /// elle passe en tête de file.
    private var movesCommandFirst: Bool {
        let t = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isWorking && t.hasPrefix("/") && !t.hasPrefix("/goal")
    }

    private var sendLabel: String {
        if movesCommandFirst { return isHead ? "Move this command to the front of the queue (⌃↵)" : "Move this command to the front of the queue" }
        if isHead { return isWorking ? "Send into the current turn (⌃↵)" : "Start a turn with this message (⌃↵)" }
        return isWorking ? "Send into the current turn" : "Start a turn with this message"
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            // Bulle : rayon 16, bord en pointillés (muted 40 %, primary 60 % en édition), texte 14 px.
            VStack(alignment: .leading, spacing: 8) {
                if !message.attachments.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(message.attachments, id: \.hashBlake3) { a in
                            AttachmentThumb(attachment: a, side: 32, radius: 6)
                        }
                    }
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.system(size: 14))
                        .foregroundStyle(isEditing ? ComposerDrawerStyle.text(scheme) : ComposerDrawerStyle.secondary(scheme))
                        .lineLimit(6)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(isEditing ? Color.accentColor.opacity(0.6) : ComposerDrawerStyle.secondary(scheme).opacity(0.4),
                                  style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            )
            .modifier(TrailingFraction(fraction: 0.8))

            HStack(spacing: 2) {
                Text(message.createdAt, format: .dateTime.hour().minute())
                    .padding(.horizontal, 4)
                    .opacity(hover ? 1 : 0)
                if isEditing {
                    Text("Editing in the composer")
                        .foregroundStyle(ComposerDrawerStyle.text(scheme))
                        .padding(.horizontal, 4)
                    Button("Cancel", action: onCancelEdit)
                        .buttonStyle(QueueGhostButtonStyle())
                        .accessibilityLabel("Cancel editing queued message")
                } else {
                    Button(action: movesCommandFirst ? onMoveToFront : onSendNow) {
                        HStack(spacing: 4) {
                            ComposerIcon(name: "arrow-up", size: 14)
                            Text("Send now")
                            if isHead { QueueKbd(text: "⌃↵") }
                        }
                    }
                    .buttonStyle(QueueGhostButtonStyle())
                    .help(sendLabel)
                    .keyboardShortcut(isHead ? KeyboardShortcut(.return, modifiers: .control) : nil)

                    Button(action: onEdit) { ComposerIcon(name: "pencil", size: 14).frame(width: 24, height: 24) }
                        .buttonStyle(QueueGhostButtonStyle(iconOnly: true))
                        .help(isLast ? "Edit in the composer (⌥↑)" : "Edit in the composer")
                        .accessibilityLabel("Edit queued message")
                        .keyboardShortcut(isLast ? KeyboardShortcut(.upArrow, modifiers: .option) : nil)

                    Button(action: onRemove) { ComposerIcon(name: "x", size: 14).frame(width: 24, height: 24) }
                        .buttonStyle(QueueGhostButtonStyle(iconOnly: true))
                        .help("Remove from queue")
                        .accessibilityLabel("Remove queued message")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
            .padding(.trailing, 4)
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Queued message \(position) of \(total), not sent")
        .contextMenu {
            Button("Edit in the composer", action: onEdit)
            Button(isWorking ? "Send into the current turn" : "Start a turn with this message", action: onSendNow)
            if !isHead { Button("Move to front", action: onMoveToFront) }
            Divider()
            Button("Remove from queue", role: .destructive, action: onRemove)
        }
    }
}

/// `max-w-[80%]` aligné à droite : la bulle prend sa largeur idéale, au plus 80 % de la place offerte.
private struct TrailingFractionLayout: Layout {
    let fraction: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let v = subviews.first else { return .zero }
        let w = proposal.width ?? 600
        let s = v.sizeThatFits(ProposedViewSize(width: w * fraction, height: nil))
        return CGSize(width: w, height: s.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let v = subviews.first else { return }
        let s = v.sizeThatFits(ProposedViewSize(width: bounds.width * fraction, height: nil))
        v.place(at: CGPoint(x: bounds.maxX - s.width, y: bounds.minY), proposal: ProposedViewSize(s))
    }
}

private struct TrailingFraction: ViewModifier {
    let fraction: CGFloat
    func body(content: Content) -> some View { TrailingFractionLayout(fraction: fraction) { content } }
}

/// Bouton `ghost-muted` taille xs de T3 (hauteur 24, rayon 8, survol foreground 5 %).
private struct QueueGhostButtonStyle: ButtonStyle {
    var iconOnly = false
    func makeBody(configuration: Configuration) -> some View {
        QueueGhostBody(configuration: configuration, iconOnly: iconOnly)
    }
}

private struct QueueGhostBody: View {
    @Environment(\.colorScheme) private var scheme
    let configuration: ButtonStyleConfiguration
    let iconOnly: Bool
    @State private var hover = false

    var body: some View {
        configuration.label
            .padding(.horizontal, iconOnly ? 0 : 6)
            .frame(height: 24)
            .foregroundStyle(hover ? ComposerDrawerStyle.text(scheme) : ComposerDrawerStyle.secondary(scheme))
            .background(hover || configuration.isPressed ? ComposerDrawerStyle.text(scheme).opacity(0.05) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

/// Touche clavier (Kbd de T3) : 11 px, fond foreground 6 %.
private struct QueueKbd: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .padding(.horizontal, 4)
            .frame(height: 18)
            .background(ComposerDrawerStyle.text(scheme).opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

// MARK: - 3. Stash (⌘S)

struct StashedPrompt: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var text: String
    var attachments: [AssetRef] = []
    var createdAt = Date()
}

/// Prompts mis de côté, persistés (UserDefaults), plus récent en tête.
@MainActor
@Observable
final class StashStore {
    private(set) var items: [StashedPrompt] = []
    /// Tiroir du stash ouvert (T3 : menuOpen, partagé entre le badge et le raccourci).
    var menuOpen = ComposerDebug.env["FONDATION_OPEN_MENU"] == "stash"
    /// Incrémenté à chaque stash : pulsation du compteur (animate-stash-pulse-count).
    private(set) var pulseKey = 0
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private var ephemeral = false
    static let limit = 50

    init(defaults: UserDefaults = .standard, key: String = "fondation.composer.stash") {
        self.defaults = defaults
        self.key = key
        if let demo = ComposerDebug.list("FONDATION_COMPOSER_STASH") {
            ephemeral = true
            items = demo.enumerated().map { i, t in StashedPrompt(text: t, createdAt: Date().addingTimeInterval(Double(-i) * 3700)) }
            return
        }
        if let data = defaults.data(forKey: key),
           let list = try? JSONDecoder().decode([StashedPrompt].self, from: data) {
            items = list
        }
    }

    var count: Int { items.count }

    /// ⌘S : met le prompt de côté. Renvoie faux si rien à stasher (l'hôte ne vide alors pas le composer).
    @discardableResult
    func stash(text: String, attachments: [AssetRef] = []) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return false }
        items.insert(StashedPrompt(text: text, attachments: attachments), at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        pulseKey += 1
        save()
        return true
    }

    /// Restore : retire l'entrée et la renvoie. Si le composer contient déjà un prompt, il est stashé à sa place.
    func restore(_ id: UUID, current: String = "", currentAttachments: [AssetRef] = []) -> StashedPrompt? {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = items.remove(at: i)
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !currentAttachments.isEmpty {
            items.insert(StashedPrompt(text: current, attachments: currentAttachments), at: 0)
        }
        if items.isEmpty { menuOpen = false }
        save()
        return entry
    }

    func delete(_ id: UUID) {
        items.removeAll { $0.id == id }
        if items.isEmpty { menuOpen = false }
        save()
    }

    private func save() {
        guard !ephemeral else { return }
        if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: key) }
    }

    /// Horodatage relatif court de T3 ("just now", "5m ago", "2h ago", "3d ago").
    static func relative(_ date: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86_400 { return "\(s / 3600)h ago" }
        return "\(s / 86_400)d ago"
    }
}

/// Raccourci ⌘S (toujours actif). Sans tiroir installé, affiche aussi l'onglet "Stash n" dans la barre d'outils.
struct StashBadge: View {
    @Bindable var stash: StashStore
    /// ⌘S : l'hôte appelle `stash.stash(...)` et vide le composer si vrai.
    let onStash: () -> Void
    let onRestore: (StashedPrompt) -> Void

    var body: some View {
        ZStack {
            Button("Stash prompt", action: onStash)
                .keyboardShortcut("s", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            if !ComposerDrawerRegistry.shared.installed, stash.count > 0 {
                StashTabButton(stash: stash, expanded: false)
                    .popover(isPresented: $stash.menuOpen, arrowEdge: .top) {
                        StashDrawerList(stash: stash, onRestore: onRestore)
                            .frame(width: 420)
                            .padding(4)
                    }
            }
        }
    }
}

/// Ligne bannière "[bookmark] Stash  n" (ComposerBannerRow inline de T3) : 24 px, rayon 12.
private struct StashTabButton: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var stash: StashStore
    let expanded: Bool
    @State private var hover = false
    @State private var pulse = false

    var body: some View {
        Button { stash.menuOpen.toggle() } label: {
            HStack(spacing: 4) {
                ComposerIcon(name: "bookmark", size: 12)
                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    .frame(width: 24)
                Text("Stash")
                    .foregroundStyle(expanded ? ComposerDrawerStyle.secondary(scheme)
                                     : (hover ? ComposerDrawerStyle.text(scheme) : ComposerDrawerStyle.secondary(scheme)))
                if expanded { Spacer(minLength: 0) }
                Text("\(stash.count)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(pulse ? Color.accentColor : ComposerDrawerStyle.secondary(scheme))
                    .frame(minWidth: 24)
                if expanded {
                    ComposerIcon(name: "chevron-down", size: 14)
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                        .frame(width: 24, height: 24)
                }
            }
            .font(.system(size: 12))
            .frame(height: 24)
            .background(hover && !expanded ? ComposerDrawerStyle.text(scheme).opacity(0.05) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(expanded ? "Close stash" : "Stashed prompts: \(stash.count). Open stash.")
        .help(expanded ? "Close stash" : "Stashed prompts: \(stash.count)")
        .onChange(of: stash.pulseKey) { _, _ in
            withAnimation(.easeOut(duration: 0.18)) { pulse = true }
            withAnimation(.easeOut(duration: 0.6).delay(0.5)) { pulse = false }
        }
    }
}

/// Liste du tiroir : [file-text] prompt (80 %) · horodatage · ×.
private struct StashDrawerList: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var stash: StashStore
    let onRestore: (StashedPrompt) -> Void

    var body: some View {
        if stash.items.isEmpty {
            HStack(spacing: 4) {
                Color.clear.frame(width: 24, height: 12)
                Text("Nothing stashed yet. Press ⌘S with a prompt in the composer to stash it.")
                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
            }
            .font(.system(size: 12))
            .frame(height: 24)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(stash.items) { item in
                        StashRow(item: item,
                                 onRestore: { stash.menuOpen = false; onRestore(item) },
                                 onDelete: { stash.delete(item.id) })
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: min(240, CGFloat(stash.items.count) * 24))
            .accessibilityLabel("Stashed prompts")
        }
    }
}

private struct StashRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: StashedPrompt
    let onRestore: () -> Void
    let onDelete: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 4) {
            ComposerIcon(name: "file-text", size: 12)
                .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                .frame(width: 24)
            Button(action: onRestore) {
                Text(item.text.isEmpty ? "\(item.attachments.count) attachment(s)" : item.text.replacingOccurrences(of: "\n", with: " "))
                    .foregroundStyle(ComposerDrawerStyle.text(scheme).opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Restore stashed prompt: \(item.text)")
            .help("Restore stashed prompt")
            Text(StashStore.relative(item.createdAt))
                .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                .padding(.trailing, 4)
            Button(action: onDelete) {
                ComposerIcon(name: "x", size: 14)
                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete stashed prompt")
            .accessibilityLabel("Delete stashed prompt")
        }
        .font(.system(size: 12))
        .frame(height: 24)
        .background(hover ? ComposerDrawerStyle.highlight(scheme) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .onHover { hover = $0 }
    }
}

// MARK: - 4. Pièces jointes

/// Vignette 64 x 64 d'une image (ComposerAttachmentStrip : rounded-lg, border/80) ou fond noir pour une vidéo.
private struct AttachmentThumb: View {
    @Environment(\.colorScheme) private var scheme
    let attachment: AssetRef
    var side: CGFloat = 64
    var radius: CGFloat = 8
    var store: FondationStoreViewModel?
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if attachment.mime.hasPrefix("video/") {
                Color.black
                Image(systemName: "play.fill").font(.system(size: 13)).foregroundStyle(.white).shadow(radius: 2)
            } else if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                ComposerDrawerStyle.highlight(scheme)
                ComposerIcon(name: "image", size: 16).foregroundStyle(ComposerDrawerStyle.secondary(scheme))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(ComposerDrawerStyle.outline(scheme).opacity(scheme == .dark ? 2.4 : 1.2), lineWidth: 1))
        .task(id: attachment.hashBlake3) {
            guard attachment.mime.hasPrefix("image/") else { return }
            if let p = ComposerDebug.localPath(attachment) { image = NSImage(contentsOfFile: p); return }
            if let store, let url = await store.downloadAssetForPreview(attachment) { image = NSImage(contentsOf: url) }
        }
    }
}

/// Pièces jointes du composer (T3) : images et vidéos en vignettes 64 px avec ×, autres fichiers en lignes
/// [icône] nom (Preview) · taille · ×.
struct AttachmentStrip: View {
    @Environment(\.colorScheme) private var scheme
    let attachments: [AssetRef]
    let store: FondationStoreViewModel
    let onRemove: (AssetRef) -> Void
    @State private var previewURL: URL?
    @State private var demo = ComposerDebug.attachments
    /// T3 : au-delà de `mediaCap` vignettes, un bouton "+N" ("Show N more image attachments") déplie le reste.
    @State private var showAllMedia = false
    static let mediaCap = 6

    private var all: [AssetRef] { attachments + demo }
    private func isMedia(_ a: AssetRef) -> Bool { a.mime.hasPrefix("image/") || a.mime.hasPrefix("video/") }

    var body: some View {
        let media = all.filter(isMedia)
        let files = all.filter { !isMedia($0) }
        if !all.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                if !media.isEmpty {
                    let overflow = showAllMedia ? 0 : max(0, media.count - Self.mediaCap)
                    HStack(spacing: 8) {
                        ForEach(Array(media.prefix(media.count - overflow)), id: \.hashBlake3) { a in
                            ZStack(alignment: .topTrailing) {
                                Button { Task { await preview(a) } } label: {
                                    AttachmentThumb(attachment: a, store: store)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(a.mime.hasPrefix("video/") ? "Play \(a.filename)" : "Preview \(a.filename)")
                                Button { remove(a) } label: {
                                    ComposerIcon(name: "x", size: 10)
                                        .foregroundStyle(.white)
                                        .frame(width: 18, height: 18)
                                        .background(Color.black.opacity(0.6))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .padding(4)
                                .accessibilityLabel("Remove \(a.filename)")
                            }
                        }
                        if overflow > 0 {
                            Button { showAllMedia = true } label: {
                                Text("+\(overflow)").font(.system(size: 12, weight: .medium)).monospacedDigit()
                                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                                    .frame(width: 64, height: 64)
                                    .background(ComposerDrawerStyle.highlight(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(overflow == 1 ? "Show 1 more image attachment" : "Show \(overflow) more image attachments")
                            .help(overflow == 1 ? "Show 1 more image attachment" : "Show \(overflow) more image attachments")
                        }
                    }
                }
                if !files.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(files, id: \.hashBlake3) { a in
                            AttachmentFileRow(attachment: a, onPreview: { Task { await preview(a) } }, onRemove: { remove(a) })
                        }
                    }
                }
            }
            .quickLookPreview($previewURL)
        }
    }

    private func remove(_ a: AssetRef) {
        if demo.contains(a) { demo.removeAll { $0 == a } } else { onRemove(a) }
    }

    private func preview(_ a: AssetRef) async {
        if let p = ComposerDebug.localPath(a) { previewURL = URL(fileURLWithPath: p); return }
        if let url = await store.downloadAssetForPreview(a) { previewURL = url } else { NSSound.beep() }
    }
}

private struct AttachmentFileRow: View {
    @Environment(\.colorScheme) private var scheme
    let attachment: AssetRef
    let onPreview: () -> Void
    let onRemove: () -> Void
    @State private var hover = false
    @State private var closeHover = false
    /// T3 : brouillon restauré dont le fichier n'est plus lisible, la ligne dit "Attach again".
    private var unavailable: Bool {
        guard let p = ComposerDebug.localPath(attachment) else { return false }
        return !FileManager.default.fileExists(atPath: p)
    }

    var body: some View {
        HStack(spacing: 8) {
            FileTypeIcon(token: FileIconToken.token(for: attachment.filename), size: 16)
            Button(action: onPreview) {
                Text(attachment.filename)
                    .font(.system(size: 14))
                    .underline(hover)
                    .foregroundStyle(ComposerDrawerStyle.text(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .disabled(unavailable)
            .accessibilityLabel("Preview \(attachment.filename)")
            Text(unavailable ? "Attach again" : ByteCountFormatter.string(fromByteCount: Int64(attachment.sizeBytes), countStyle: .file))
                .font(.system(size: 12))
                .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
            Button(action: onRemove) {
                ComposerIcon(name: "x", size: 14)
                    .foregroundStyle(closeHover ? ComposerDrawerStyle.text(scheme) : ComposerDrawerStyle.secondary(scheme))
                    .frame(width: 24, height: 24)
                    .background(closeHover ? ComposerDrawerStyle.text(scheme).opacity(0.05) : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { closeHover = $0 }
            .accessibilityLabel("Remove \(attachment.filename)")
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Preview", action: onPreview)
            Button("Remove", role: .destructive, action: onRemove)
        }
    }
}

// MARK: - 5. Tiroir accroché au composer

/// Indique que l'hôte a posé `composerAttachedDrawer` : les vues historiques placées dans le composer
/// (menu, file, onglet stash) se taisent alors pour ne pas doubler l'affichage.
@MainActor
@Observable
final class ComposerDrawerRegistry {
    static let shared = ComposerDrawerRegistry()
    var installed = false
}

/// Tiroir T3 au-dessus du composer : menu du déclencheur (prioritaire) ou stash (onglet replié à droite,
/// liste pleine largeur dépliée), plus la file des messages au-dessus. Glissé de 17 px sous le composer.
struct ComposerAttachedDrawer: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var triggers: ComposerTriggerController
    let onSelect: (ComposerTriggerItem) -> Void
    var onViewInstructions: ((String) -> Void)?
    @Bindable var queue: QueuedMessagesStore
    let threadId: String?
    let isWorking: Bool
    let onEditQueued: (QueuedMessage) -> Void
    let onSendQueued: (QueuedMessage) -> Void
    @Bindable var stash: StashStore
    let onRestore: (StashedPrompt) -> Void
    /// Question en attente (T3 : tiroir au-dessus du composer, sous la file).
    var pendingQuestion: ComposerPendingQuestionPanel? = nil

    /// Menu de déclencheur ou liste du stash ouverte : dessinés par-dessus la timeline.
    var overlays: Bool { triggers.isOpen || stash.menuOpen }

    var body: some View {
        VStack(spacing: 0) {
            QueuedMessagesView(queue: queue, threadId: threadId, isWorking: isWorking,
                               onEdit: onEditQueued, onSendNow: onSendQueued, attached: true)
            if triggers.isOpen {
                ComposerTriggerMenu(controller: triggers, onSelect: onSelect,
                                    onViewInstructions: onViewInstructions, attached: true)
                    .padding(.bottom, ComposerDrawerStyle.overlap)
                    .background(ComposerDrawerSurface())
                    .padding(.horizontal, ComposerDrawerStyle.inset)
            } else if stash.menuOpen {
                VStack(spacing: 0) {
                    StashTabButton(stash: stash, expanded: true)
                    StashDrawerList(stash: stash, onRestore: onRestore)
                }
                .padding(.horizontal, 4)
                .padding(.top, 4)
                .padding(.bottom, ComposerDrawerStyle.overlap + 4)
                .background(ComposerDrawerSurface())
                .padding(.horizontal, ComposerDrawerStyle.inset)
            } else if let q = pendingQuestion {
                q
            } else if stash.count > 0 {
                HStack {
                    Spacer(minLength: 0)
                    StashTabButton(stash: stash, expanded: false)
                        .fixedSize()
                        .padding(.horizontal, 4)
                        .padding(.top, 5)
                        .padding(.bottom, ComposerDrawerStyle.overlap + 5)
                        .background(ComposerDrawerSurface())
                }
                .padding(.horizontal, ComposerDrawerStyle.inset)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { ComposerDrawerRegistry.shared.installed = true }
    }
}

extension View {
    /// Pose le tiroir T3 au-dessus de ce composer (à appliquer hors du `clipShape` du composer).
    /// Le tiroir est dessiné derrière : ses 17 px du bas passent sous le bord haut du composer.
    func composerAttachedDrawer(_ drawer: ComposerAttachedDrawer) -> some View {
        modifier(ComposerDrawerHost(drawer: drawer))
    }
}

/// Hauteur visible des éléments permanents du tiroir (file, onglet "Stash n").
private struct ComposerDrawerHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Comme dans T3, la file et l'onglet "Stash n" font partie du flux au-dessus du composer : la
/// place est réservée, et les bannières du thread (Wake now, Un-settle…) passent au-dessus au lieu
/// d'être recouvertes. Le menu d'un déclencheur et la liste du stash ouverte restent en surimpression.
private struct ComposerDrawerHost: ViewModifier {
    let drawer: ComposerAttachedDrawer
    @State private var reserved: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background(alignment: .top) {
                drawer
                    .background(GeometryReader { g in
                        Color.clear.preference(key: ComposerDrawerHeightKey.self,
                                               value: drawer.overlays ? -1 : g.size.height)
                    })
                    .alignmentGuide(.top) { d in d[.bottom] - ComposerDrawerStyle.overlap }
            }
            .onPreferenceChange(ComposerDrawerHeightKey.self) { h in
                // -1 : surimpression transitoire, on garde la place déjà réservée.
                if h >= 0 { reserved = max(0, h - ComposerDrawerStyle.overlap) }
            }
            .padding(.top, reserved)
    }
}

// MARK: - 6. Icônes

/// Icônes lucide du composer (balisage lucide-react 0.561, `scratchpad/lucide.mjs`), trait 2/24.
enum ComposerIconSet {
    static let lucide: [String: String] = [
        "user-round": #"<circle cx="12" cy="8" r="5"/><path d="M20 21a8 8 0 0 0-16 0"/>"#,
        // Version T3 (tracé relevé dans le DOM du badge Stash).
        "bookmark": #"<path d="M17 3a2 2 0 0 1 2 2v15a1 1 0 0 1-1.496.868l-4.512-2.578a2 2 0 0 0-1.984 0l-4.512 2.578A1 1 0 0 1 5 20V5a2 2 0 0 1 2-2z"/>"#,
        "blocks": #"<path d="M10 22V7a1 1 0 0 0-1-1H4a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-5a1 1 0 0 0-1-1H2"/><rect x="14" y="2" width="8" height="8" rx="1"/>"#,
        "package": #"<path d="M11 21.73a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73z"/><path d="M12 22V12"/><polyline points="3.29 7 12 12 20.71 7"/><path d="m7.5 4.27 9 5.15"/>"#,
        "settings": #"<path d="M9.671 4.136a2.34 2.34 0 0 1 4.659 0 2.34 2.34 0 0 0 3.319 1.915 2.34 2.34 0 0 1 2.33 4.033 2.34 2.34 0 0 0 0 3.831 2.34 2.34 0 0 1-2.33 4.033 2.34 2.34 0 0 0-3.319 1.915 2.34 2.34 0 0 1-4.659 0 2.34 2.34 0 0 0-3.32-1.915 2.34 2.34 0 0 1-2.33-4.033 2.34 2.34 0 0 0 0-3.831A2.34 2.34 0 0 1 6.35 6.051a2.34 2.34 0 0 0 3.319-1.915"/><circle cx="12" cy="12" r="3"/>"#,
        "folder": #"<path d="M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z"/>"#,
        "file-text": #"<path d="M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z"/><path d="M14 2v5a1 1 0 0 0 1 1h5"/><path d="M10 9H8"/><path d="M16 13H8"/><path d="M16 17H8"/>"#,
        "x": #"<path d="M18 6 6 18"/><path d="m6 6 12 12"/>"#,
        "chevron-down": #"<path d="m6 9 6 6 6-6"/>"#,
        "arrow-up": #"<path d="m5 12 7-7 7 7"/><path d="M12 19V5"/>"#,
        "pencil": #"<path d="M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z"/><path d="m15 5 4 4"/>"#,
        "git-pull-request": #"<circle cx="18" cy="18" r="3"/><circle cx="6" cy="6" r="3"/><path d="M13 6h3a2 2 0 0 1 2 2v7"/><line x1="6" x2="6" y1="9" y2="21"/>"#,
        "git-pull-request-draft": #"<circle cx="18" cy="18" r="3"/><circle cx="6" cy="6" r="3"/><path d="M18 6V5"/><path d="M18 11v-1"/><line x1="6" x2="6" y1="9" y2="21"/>"#,
        "git-pull-request-closed": #"<circle cx="6" cy="6" r="3"/><path d="M6 9v12"/><path d="m21 3-6 6"/><path d="m21 9-6-6"/><path d="M18 11.5V15"/><circle cx="18" cy="18" r="3"/>"#,
        "git-merge": #"<circle cx="18" cy="18" r="3"/><circle cx="6" cy="6" r="3"/><path d="M6 21V9a9 9 0 0 0 9 9"/>"#,
        "image": #"<rect width="18" height="18" x="3" y="3" rx="2" ry="2"/><circle cx="9" cy="9" r="2"/><path d="m21 15-3.086-3.086a2 2 0 0 0-2.828 0L6 21"/>"#,
    ]
}

/// Calques d'un balisage SVG (path, rect, circle, line, polyline), avec opacité et règle de remplissage.
struct SVGLayer {
    let path: Path
    let opacity: Double
    let evenOdd: Bool
}

@MainActor enum SVGMarkup {
    private static var cache: [String: [SVGLayer]] = [:]

    static func layers(_ markup: String) -> [SVGLayer] {
        if let l = cache[markup] { return l }
        let elRe = try! NSRegularExpression(pattern: #"<(path|rect|circle|line|polyline)\s([^>]*?)/?>"#)
        let atRe = try! NSRegularExpression(pattern: #"([a-z-]+)="([^"]*)""#)
        let ns = markup as NSString
        var out: [SVGLayer] = []
        for m in elRe.matches(in: markup, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: m.range(at: 1))
            let attrs = ns.substring(with: m.range(at: 2)) as NSString
            var a: [String: String] = [:]
            for am in atRe.matches(in: attrs as String, range: NSRange(location: 0, length: attrs.length)) {
                a[attrs.substring(with: am.range(at: 1))] = attrs.substring(with: am.range(at: 2))
            }
            func n(_ k: String) -> CGFloat { CGFloat(Double(a[k] ?? "0") ?? 0) }
            var p = Path()
            switch tag {
            case "path": p = SVGPath.parse(a["d"] ?? "")
            case "rect":
                let r = CGRect(x: n("x"), y: n("y"), width: n("width"), height: n("height"))
                let rx = max(n("rx"), n("ry"))
                if rx > 0 { p.addRoundedRect(in: r, cornerSize: CGSize(width: rx, height: rx)) } else { p.addRect(r) }
            case "circle":
                let r = n("r")
                p.addEllipse(in: CGRect(x: n("cx") - r, y: n("cy") - r, width: 2 * r, height: 2 * r))
            case "line":
                p.move(to: CGPoint(x: n("x1"), y: n("y1"))); p.addLine(to: CGPoint(x: n("x2"), y: n("y2")))
            case "polyline":
                let v = (a["points"] ?? "").split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
                for i in stride(from: 0, to: v.count - 1, by: 2) {
                    let pt = CGPoint(x: v[i], y: v[i + 1])
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
            default: break
            }
            out.append(SVGLayer(path: p, opacity: Double(a["opacity"] ?? "1") ?? 1, evenOdd: a["fill-rule"] == "evenodd"))
        }
        cache[markup] = out
        return out
    }
}

/// Icône lucide au trait (couleur = `foregroundStyle`). Retombe sur la table lucide des réglages.
struct ComposerIcon: View {
    let name: String
    var size: CGFloat = 16

    var body: some View {
        if let markup = ComposerIconSet.lucide[name] {
            let layers = SVGMarkup.layers(markup)
            Canvas { ctx, sz in
                let s = sz.width / 24
                for l in layers {
                    ctx.stroke(l.path.applying(CGAffineTransform(scaleX: s, y: s)), with: .foreground,
                               style: StrokeStyle(lineWidth: 2 * s, lineCap: .round, lineJoin: .round))
                }
            }
            .frame(width: size, height: size)
        } else {
            LucideIcon(name: name, size: size)
        }
    }
}

/// Jeton d'icône de fichier T3 (pierre file-tree-builtin-*) d'après le nom.
enum FileIconToken {
    static func token(for name: String) -> String {
        let lower = name.lowercased()
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.") { return "docker" }
        if lower.hasPrefix(".git") { return "git" }
        switch (lower as NSString).pathExtension {
        case "md", "markdown", "mdx": return "markdown"
        case "rs": return "rust"
        case "swift": return "swift"
        case "ts", "mts", "cts": return "typescript"
        case "tsx", "jsx": return "react"
        case "js", "mjs", "cjs": return "javascript"
        case "json", "jsonc": return "json"
        case "py": return "python"
        case "go": return "go"
        case "html", "htm": return "html"
        case "css", "scss": return "css"
        case "png", "jpg", "jpeg", "gif", "heic", "webp", "ico", "bmp": return "image"
        case "svg": return "svg"
        case "txt", "log": return "text"
        case "yml", "yaml": return "yml"
        case "sh", "bash", "zsh", "fish": return "bash"
        case "c", "h": return "c"
        case "cpp", "cc", "hpp", "cxx": return "cpp"
        case "rb": return "ruby"
        case "zip", "tar", "gz", "tgz", "7z": return "zip"
        case "csv", "tsv": return "table"
        case "sql", "db", "sqlite": return "database"
        default: return "default"
        }
    }

    /// Teintes T3 (zZ) : [clair, sombre].
    static let colors: [String: (UInt32, UInt32)] = [
        "bash": (0x199F43, 0x5ECC71), "c": (0x1A85D4, 0x69B1FF), "cpp": (0x1A85D4, 0x69B1FF),
        "css": (0x693ACF, 0x9D6AFB), "database": (0xA631BE, 0xD568EA), "default": (0x84848A, 0xADADB1),
        "docker": (0x1A85D4, 0x69B1FF), "git": (0xFF8C5B, 0xD5512F), "go": (0x1CA1C7, 0x68CDF2),
        "html": (0xD47628, 0xFFA359), "image": (0xD32A61, 0xFF678D), "javascript": (0xD5A910, 0xFFD452),
        "json": (0xD47628, 0xFFA359), "markdown": (0x199F43, 0x5ECC71), "python": (0x1A85D4, 0x69B1FF),
        "react": (0x1CA1C7, 0x68CDF2), "ruby": (0xD52C36, 0xFF6762), "rust": (0xD47628, 0xFFA359),
        "svg": (0xD47628, 0xFFA359), "swift": (0xD47628, 0xFFA359), "table": (0x17A5AF, 0x64D1DB),
        "text": (0x84848A, 0xADADB1), "typescript": (0x1A85D4, 0x69B1FF), "yml": (0x84848A, 0xADADB1),
        "zip": (0x84848A, 0xADADB1),
    ]

    /// Tracés pierre (viewBox 16), relevés dans le sprite SVG de T3.
    static let markup: [String: String] = [
        "default": #"<path d="M8 1v3a3 3 0 0 0 3 3h3v5.5a2.5 2.5 0 0 1-2.5 2.5h-7A2.5 2.5 0 0 1 2 12.5v-9A2.5 2.5 0 0 1 4.5 1z" opacity=".4"/><path d="M9.5 1a.5.5 0 0 1 .354.146l4 4A.5.5 0 0 1 14 5.5V6h-3a2 2 0 0 1-2-2V1z"/>"#,
        "markdown": #"<path d="M1 12V4h2l2 2.5L7 4h2v8H7V7.5l-2 2-2-2V12zm9-3 3 3.5L16 9h-2V4h-2v5z"/>"#,
        "rust": #"<path fill-rule="evenodd" d="M8 .8a.2.2 0 0 1 .18.1l.38.6.16.02.5-.53.01-.01a.2.2 0 0 1 .33.08l.25.68.16.05.59-.43h.02a.2.2 0 0 1 .3.14l.12.71.15.08.65-.3a.2.2 0 0 1 .2.02.2.2 0 0 1 .1.18l-.03.72.12.1.71-.16a.2.2 0 0 1 .25.25l-.17.7q.06.06.1.13l.73-.03A.2.2 0 0 1 14 4a.2.2 0 0 1 .02.2l-.3.66.08.14.71.12a.2.2 0 0 1 .14.32l-.43.59.05.16.68.25a.2.2 0 0 1 .07.35l-.53.49.01.16.62.38a.2.2 0 0 1 0 .36l-.62.38-.01.16.53.5a.2.2 0 0 1-.07.34l-.68.25-.05.16.43.59a.2.2 0 0 1-.14.32l-.72.12-.07.15.3.65a.2.2 0 0 1-.02.2.2.2 0 0 1-.18.1l-.72-.03-.1.13.16.7a.2.2 0 0 1-.25.25l-.7-.17-.13.1.03.73a.2.2 0 0 1-.1.18.2.2 0 0 1-.2.02l-.66-.3-.14.08-.12.71a.2.2 0 0 1-.32.14l-.59-.43-.16.05-.25.68a.2.2 0 0 1-.34.07l-.5-.53-.16.01-.38.62a.2.2 0 0 1-.36 0l-.38-.62-.16-.01-.5.53a.2.2 0 0 1-.34-.07l-.25-.68-.16-.05-.59.43a.2.2 0 0 1-.32-.14L5 13.78l-.15-.07-.65.3a.2.2 0 0 1-.2-.02.2.2 0 0 1-.1-.18l.03-.72-.13-.1-.7.16a.2.2 0 0 1-.25-.25l.17-.7-.1-.13-.73.03a.2.2 0 0 1-.2-.3l.3-.66-.08-.14-.71-.12a.2.2 0 0 1-.14-.32l.43-.59-.05-.16-.68-.25A.2.2 0 0 1 1 9.22l.53-.5-.02-.16-.6-.38A.2.2 0 0 1 .8 8a.2.2 0 0 1 .1-.18l.6-.38.02-.16-.53-.5a.2.2 0 0 1 .07-.34l.68-.25.05-.16-.43-.59a.2.2 0 0 1 .14-.32L2.2 5l.08-.15L2 4.2a.2.2 0 0 1 .2-.3l.72.03.1-.13-.16-.7a.2.2 0 0 1 .25-.25l.7.16.13-.1-.03-.72A.2.2 0 0 1 4 2a.2.2 0 0 1 .2-.02l.65.3L5 2.2l.12-.71v-.03a.2.2 0 0 1 .32-.1l.59.41.16-.04.25-.68.01-.02A.2.2 0 0 1 6.8.99l.49.53.16-.02.38-.61.02-.02A.2.2 0 0 1 8 .79M6.8 9.45h1.26l.06.01q.03.01.03.05v1.52q0 .07-.09.06h-4.5A5.4 5.4 0 0 0 8 13.420a5.4 5.4 0 0 0 4.45-2.33h-2.42c-.36 0-.68-.5-.77-.75-.08-.22-.2-.91-.25-1.12-.15-.61-.59-.71-.78-.73H6.8zM8 2.58a5.4 5.4 0 0 0-4.07 1.85h5.74l.17.02c.23.03.6.12.96.350.34.23.83.68.83 1.4 0 .66-.55 1.16-1.08 1.5.42.33.7.53.86 1.44.04.17.34.32.62.29.29-.03.62-.16.62-.75v-.24q0-.1.07-.1h.68A5.43 5.43 0 0 0 8 2.59M2.96 6.03a5.4 5.4 0 0 0-.19 3.37h1.66V6.03zM6.8 7.06h1.66c.35 0 .77-.12.77-.47 0-.42-.55-.53-.65-.53H6.8z"/>"#,
        "swift": #"<path d="M9.63 1c6.15 4.35 4.16 9.15 4.16 9.15s1.75 2.05 1.04 3.85c0 0-.72-1.26-1.930-1.26-1.17 0-1.85 1.26-4.2 1.26C3.47 14 1 9.46 1 9.46c4.71 3.22 7.93.94 7.93.94C6.8 9.12 2.29 3 2.29 3c3.93 3.47 5.63 4.39 5.63 4.39-1.01-.87-3.86-5.13-3.86-5.13C6.34 4.66 10.86 8 10.86 8c1.28-3.7-1.23-7-1.23-7"/>"#,
        "typescript": #"<path d="M8 1C2.24 1 1 2.24 1 8s1.24 7 7 7 7-1.24 7-7-1.24-7-7-7" opacity=".2"/><path d="M8.1 9.64h.95c.04.62.28.76 1.28.76s1.2-.14 1.2-.85c0-.66-.2-.85-1.2-1.07-1.79-.38-2.18-.7-2.18-1.86C8.15 5.3 8.54 5 10.31 5c1.67 0 2.04.26 2.07 1.42h-.95c-.02-.43-.23-.53-1.1-.53-1 0-1.22.14-1.22.74 0 .52.22.7 1.24.92 1.76.38 2.15.73 2.15 2 0 1.44-.4 1.75-2.24 1.75-1.8 0-2.18-.3-2.15-1.66m-3 1.570V5.99H3.5v-.9h4.21v.9H6.1v5.22z"/>"#,
        "javascript": #"<path d="M8 1C2.24 1 1 2.24 1 8s1.24 7 7 7 7-1.24 7-7-1.24-7-7-7" opacity=".2"/><path d="M8.1 9.64h.95c.04.62.28.76 1.28.76s1.2-.14 1.2-.85c0-.66-.2-.85-1.2-1.07-1.79-.38-2.18-.7-2.18-1.86C8.15 5.3 8.54 5 10.31 5c1.67 0 2.04.26 2.07 1.42h-.95c-.02-.43-.23-.53-1.1-.53-1 0-1.22.14-1.22.74 0 .52.22.7 1.24.92 1.76.38 2.15.73 2.15 2 0 1.44-.4 1.75-2.24 1.75-1.8 0-2.18-.3-2.15-1.66M3.5 9.5h.98c0 .76.15.92.85.92.77 0 .94-.18.94-1.02V5.1h1v4.34c0 1.54-.35 1.87-1.92 1.87-1.55 0-1.890-.32-1.86-1.8"/>"#,
        "json": #"<path d="M13.25 11.5V9.75a.5.5 0 0 1 .36-.48l.55-.15a1.16 1.16 0 0 0 0-2.24l-.55-.15a.5.5 0 0 1-.36-.48V4.5a2.5 2.5 0 0 0-2.5-2.5h-.25a.5.5 0 0 0 0 1h.25a1.5 1.5 0 0 1 1.5 1.5v1.75a1.5 1.5 0 0 0 1.090 1.44l.54.15a.16.16 0 0 1 0 .32l-.54.15a1.5 1.5 0 0 0-1.090 1.44v1.75a1.5 1.5 0 0 1-1.5 1.5h-.25a.5.5 0 0 0 0 1h.25a2.5 2.5 0 0 0 2.5-2.5m-10.5 0V9.75a.5.5 0 0 0-.36-.48l-.55-.15a1.16 1.16 0 0 1 0-2.24l.55-.15a.5.5 0 0 0 .36-.48V4.5A2.5 2.5 0 0 1 5.25 2h.25a.5.5 0 0 1 0 1h-.25a1.5 1.5 0 0 0-1.5 1.5v1.75a1.5 1.5 0 0 1-1.090 1.44l-.54.15a.16.16 0 0 0 0 .32l.54.15a1.5 1.5 0 0 1 1.090 1.45v1.74a1.5 1.5 0 0 0 1.5 1.5h.25a.5.5 0 0 1 0 1h-.25a2.5 2.5 0 0 1-2.5-2.5"/>"#,
        "image": #"<path d="M12.5 2A2.5 2.5 0 0 1 15 4.5v4.67l-4.05-3.54-4.08 4.08-3-2L1 10.6V4.5A2.5 2.5 0 0 1 3.5 2z" opacity=".3"/><path d="M15 10.5v1a2.5 2.5 0 0 1-2.5 2.5h-9a2.5 2.5 0 0 1-2.46-2.040L4 9l3 2 4-4zm-7-5a1.5 1.5 0 1 1-3 0 1.5 1.5 0 0 1 3 0"/>"#,
        "text": #"<path fill-rule="evenodd" d="M8 4a3 3 0 0 0 3 3h3v5.5a2.5 2.5 0 0 1-2.5 2.5h-7A2.5 2.5 0 0 1 2 12.5v-9A2.5 2.5 0 0 1 4.5 1H8z" opacity=".4"/><path d="M8.5 11a.5.5 0 0 1 0 1h-3a.5.5 0 0 1 0-1zm2-2a.5.5 0 0 1 0 1h-5a.5.5 0 0 1 0-1zm-1-8a.5.5 0 0 1 .354.146l4 4A.5.5 0 0 1 14 5.5V6h-3a2 2 0 0 1-2-2V1z"/>"#,
        "yml": #"<path d="M7.5 2A1.5 1.5 0 0 1 9 3.5v3A1.5 1.5 0 0 1 7.5 8h-2v2A1.5 1.5 0 0 0 7 11.5v-1A1.5 1.5 0 0 1 8.5 9h5a1.5 1.5 0 0 1 1.5 1.5v3a1.5 1.5 0 0 1-1.5 1.5h-5A1.5 1.5 0 0 1 7 13.5v-1A2.5 2.5 0 0 1 4.5 10V8h-2A1.5 1.5 0 0 1 1 6.5v-3A1.5 1.5 0 0 1 2.5 2zm1 8a.5.5 0 0 0-.5.5v3a.5.5 0 0 0 .5.5h5a.5.5 0 0 0 .5-.5v-3a.5.5 0 0 0-.5-.5zm-6-7a.5.5 0 0 0-.5.5v3a.5.5 0 0 0 .5.5h5a.5.5 0 0 0 .5-.5v-3a.5.5 0 0 0-.5-.5z"/>"#,
        "html": #"<path d="M8 1C2.24 1 1 2.24 1 8s1.24 7 7 7 7-1.24 7-7-1.24-7-7-7" opacity=".2"/><path d="M10.48 3.76a.5.5 0 0 1 .4.58L10.6 5.8h1.14a.5.5 0 0 1 0 1h-1.32L10 9.2h1.08a.5.5 0 0 1 0 1H9.8l-.3 1.64a.5.5 0 1 1-.98-.18l.27-1.46H6.4l-.3 1.64a.5.5 0 1 1-.98-.18l.27-1.46H4.25a.5.5 0 0 1 0-1h1.32L6 6.8H4.93a.5.5 0 0 1 0-1H6.2l.3-1.64a.5.5 0 1 1 .98.18L7.2 5.8h2.4l.3-1.64a.5.5 0 0 1 .58-.4M6.58 9.2h2.4l.44-2.4h-2.4z"/>"#,
        "bash": #"<path d="M8 1C2.24 1 1 2.24 1 8s1.24 7 7 7 7-1.24 7-7-1.24-7-7-7" opacity=".2"/><path d="M11.5 11a.5.5 0 0 1 0 1h-3a.5.5 0 0 1 0-1zM7 6.75C7 6.42 6.64 6 6 6s-1 .42-1 .75q-.01.25.22.41.26.21.89.35.74.14 1.28.53c.37.29.61.7.61 1.21 0 .87-.68 1.5-1.5 1.7v.55a.5.5 0 0 1-1 0v-.56c-.82-.18-1.5-.82-1.5-1.69a.5.5 0 0 1 1 0c0 .33.36.75 1 .75s1-.42 1-.75q.01-.25-.22-.41a2 2 0 0 0-.89-.35q-.74-.14-1.28-.53A1.5 1.5 0 0 1 4 6.75c0-.87.68-1.5 1.5-1.7V4.5a.5.5 0 0 1 1 0v.56c.82.18 1.5.82 1.5 1.69a.5.5 0 0 1-1 0"/>"#,
        "svg": #"<path d="M5 7a2 2 0 0 1 2-2h6a2 2 0 0 1 2 2v6a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2z"/><path d="M6 1a5 5 0 0 1 4.58 3H7a3 3 0 0 0-3 3v3.58A5 5 0 0 1 6 1" opacity=".5"/>"#,
        "table": #"<path d="M8 4a3 3 0 0 0 3 3h3v5.5a2.5 2.5 0 0 1-2.5 2.5h-7A2.5 2.5 0 0 1 2 12.5v-9A2.5 2.5 0 0 1 4.5 1H8z" opacity=".4"/><path d="M11.5 8a.5.5 0 0 1 .5.5v4a.5.5 0 0 1-.5.5h-7a.5.5 0 0 1-.5-.5v-4a.5.5 0 0 1 .5-.5zM5 12h2.5v-1H5zm3.5 0H11v-1H8.5zM5 10h2.5V9H5zm3.5 0H11V9H8.5zm1-9a.5.5 0 0 1 .354.146l4 4A.5.5 0 0 1 14 5.5V6h-3a2 2 0 0 1-2-2V1z"/>"#,
        "git": #"<path d="M14.74 7.38 8.62 1.26a.9.9 0 0 0-1.27 0L6.08 2.53l1.61 1.61a1.07 1.07 0 0 1 1.36 1.37l1.55 1.55a1.07 1.07 0 0 1 1.1 1.77 1.07 1.07 0 0 1-1.74-1.16L8.5 6.22v3.8a1.07 1.07 0 1 1-.89-.02V6.15a1.07 1.07 0 0 1-.58-1.4l-1.58-1.6-4.2 4.2a.9.9 0 0 0 0 1.27l6.12 6.12a.9.9 0 0 0 1.27 0l6.09-6.09a.9.9 0 0 0 0-1.27"/>"#,
        "zip": #"<path d="M4.585 2a2 2 0 0 1 1.028.285l1.788 1.072a1 1 0 0 0 .514.143H12A2 2 0 0 1 13.935 5H0V4a2 2 0 0 1 2-2z" opacity=".5"/><path fill-rule="evenodd" d="M14 12a2 2 0 0 1-2 2H2a2 2 0 0 1-2-2v-1.25h1v-1H0V6h14zM9.9 8.25c-.883 0-1.9.5-1.9.5H7v1h1v1s1.017.5 1.9.5c.884 0 1.6-.672 1.6-1.5s-.716-1.5-1.6-1.5M2 9.75v1h1v-1zm2 0v1h1v-1zm2 0v1h1v-1zm-5-1v1h1v-1zm2 0v1h1v-1zm2 0v1h1v-1z"/>"#,
    ]
}

/// Icône de fichier T3 remplie et teintée (jeton → tracé pierre 16 px + couleur zZ).
struct FileTypeIcon: View {
    @Environment(\.colorScheme) private var scheme
    let token: String
    var size: CGFloat = 16

    var body: some View {
        let key = FileIconToken.markup[token] != nil ? token : "default"
        let layers = SVGMarkup.layers(FileIconToken.markup[key] ?? "")
        let tint = FileIconToken.colors[token] ?? FileIconToken.colors["default"]!
        Canvas { ctx, sz in
            let s = sz.width / 16
            for l in layers {
                var c = ctx
                c.opacity = l.opacity
                c.fill(l.path.applying(CGAffineTransform(scaleX: s, y: s)), with: .foreground,
                       style: FillStyle(eoFill: l.evenOdd))
            }
        }
        .frame(width: size, height: size)
        .foregroundStyle(T3.hex(scheme == .dark ? tint.1 : tint.0))
    }
}
