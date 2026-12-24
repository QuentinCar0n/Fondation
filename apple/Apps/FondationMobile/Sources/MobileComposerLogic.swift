import UIKit
import FondationKit
import Observation
import SwiftUI

// Logique des déclencheurs du composer (`@` fichiers, `/` commandes, `$` skills, `#` pull requests),
// copiée de FondationMac/Sources/ComposerTriggers.swift (logique pure, sans AppKit) pour la cible iOS.
// Ne pas modifier ici sans reporter le changement côté Mac.

enum ComposerDebug {
    static let env = ProcessInfo.processInfo.environment
    /// iOS : les variables arrivent aussi en argument de lancement (-KEY VALUE, donc UserDefaults).
    static func value(_ key: String) -> String? { env[key] ?? UserDefaults.standard.string(forKey: key) }
    static var text: String? { value("FONDATION_COMPOSER_TEXT") }
    static func list(_ key: String) -> [String]? {
        guard let raw = value(key), !raw.isEmpty else { return nil }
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
    /// "```" en début de ligne : choix du langage du bloc de code.
    case codeLanguage = "`"

    /// Titre du menu, repris (libellé d'accessibilité de la liste).
    var menuTitle: String {
        switch self {
        case .mention: return "Files and folders"
        case .command: return "Commands"
        case .skill: return "Skills"
        case .pullRequest: return "Pull requests"
        case .codeLanguage: return "Search languages"
        }
    }

    /// Texte de liste vide.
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
    /// [threads-B2] Use-composer-command-menu : projet sans dépôt distant (pullRequestRepository null).
    static let pullRequestsUnavailable = "Pull requests are unavailable for this project."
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
    /// Règles : le jeton commence en début de texte ou après un blanc ; `/` seulement en début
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

/// Commandes `/` natives (+ /compact, /fork, /settle déjà gérées par l'app).
enum ComposerBuiltinCommand: String, CaseIterable, Identifiable, Sendable {
    case model, side, btw, clear, compact, fork, settle
    /// [ios-threads] `USAGE_LIMITS_COMMAND` et `/feedback` (ComposerUsageLimits, ComposerFeedback).
    case usageLimits = "usage-limits", feedback

    var id: String { rawValue }
    var token: String { "/" + rawValue }

    var summary: String {
        switch self {
        case .model: return "Switch response model for this chat"
        case .side: return "Ask a side question in a new side chat"
        case .btw: return "Same as /side"
        case .clear: return "Start a fresh session"
        case .compact: return "Compact the conversation to free context"
        case .fork: return "Fork this chat into a new one"
        case .settle: return "Settle this chat"
        case .usageLimits: return "Show this provider's usage limits"
        case .feedback: return "Send feedback about this chat to the provider"
        }
    }

    /// Vrai : la commande attend une question (`/side <question>`), on insère le jeton et on laisse taper.
    /// Faux : la commande s'exécute dès la sélection.
    var takesArgument: Bool { self == .side || self == .btw || self == .feedback }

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

/// Source d'un skill (badge : icône + "Personal Skill", "Project Skill"…).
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
    /// Icône lucide (sw : blocks, folder, user-round, settings, package).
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
    /// Icône de fichier (jeton pierre : markdown, rust…) ou dossier.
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
    /// Préfixe secondaire du libellé.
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
    /// [threads-B2] Machines liées : id, nom.
    var environments: [MobileThreadB2Environment] = []
}

enum ComposerTriggerPrefs {
    /// Montrer les skills dans le menu `/` (réglage "skills shown if setting is on").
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
            // [threads-B2] Machines d'abord (requête non vide), description "Machine".
            let envRows = MobileThreadB2Environment.items(sources.environments, query: q)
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
            return envRows + ranked(rows, query: q)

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
            // Sans requête, les skills sont regroupés par source (App, Personal, Project, Provider, Repo, System).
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

    /// Langages proposés par le sélecteur de bloc de code (identifiants Shiki).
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
    /// [threads-B2] Vrai quand le projet n'a pas de remote origin.
    private(set) var pullRequestRepositoryMissing = false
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
        if t.kind == .pullRequest, pullRequestRepositoryMissing {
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
            && (UserDefaults.standard.object(forKey: ComposerTriggerPrefs.showSkillsInSlashMenu) as? Bool ?? true)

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
                let envs = await MobileThreadB2Environment.load(store)
                let paths = await store.fetchProjectPaths(projectId: pid, query: query, limit: 80)
                guard let self, !Task.isCancelled else { return }
                self.sources.environments = envs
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
            pullRequestRepositoryMissing = false
            Task { [weak self] in
                let missing = await MobileThreadB2.remoteMissing(store, projectId: pid)
                await store.refreshPullRequestsAndIssues(projectId: pid)
                guard let self else { return }
                self.pullRequestRepositoryMissing = missing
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

/// Jeton d'icône de fichier (teintes zZ), version réduite pour iOS.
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
        case "txt", "log": return "text"
        case "yml", "yaml": return "yml"
        case "sh", "bash", "zsh", "fish": return "bash"
        default: return "default"
        }
    }

    static let colors: [String: (UInt32, UInt32)] = [
        "bash": (0x199F43, 0x5ECC71), "css": (0x693ACF, 0x9D6AFB), "default": (0x84848A, 0xADADB1),
        "docker": (0x1A85D4, 0x69B1FF), "git": (0xFF8C5B, 0xD5512F), "go": (0x1CA1C7, 0x68CDF2),
        "html": (0xD47628, 0xFFA359), "image": (0xD32A61, 0xFF678D), "javascript": (0xD5A910, 0xFFD452),
        "json": (0xD47628, 0xFFA359), "markdown": (0x199F43, 0x5ECC71), "python": (0x1A85D4, 0x69B1FF),
        "react": (0x1CA1C7, 0x68CDF2), "rust": (0xD47628, 0xFFA359), "swift": (0xD47628, 0xFFA359),
        "text": (0x84848A, 0xADADB1), "typescript": (0x1A85D4, 0x69B1FF), "yml": (0x84848A, 0xADADB1),
    ]
}

/// Auto-complétion du clavier dans le champ de message : suggestions QuickType, prédictions en ligne
/// (texte gris), correction et orthographe. Le TextField vertical SwiftUI est un UITextView : réglage posé
/// au début de l'édition, seulement pour le composer (libellé d'accessibilité « Message … »).
@MainActor
enum MobileComposerAutocomplete {
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(forName: UITextView.textDidBeginEditingNotification, object: nil, queue: .main) { n in
            guard let tv = n.object as? UITextView else { return }
            MainActor.assumeIsolated {
                guard tv.accessibilityLabel?.hasPrefix("Message") == true || tv.isComposerField else { return }
                var changed = false
                if tv.autocorrectionType != .yes { tv.autocorrectionType = .yes; changed = true }
                if tv.spellCheckingType != .yes { tv.spellCheckingType = .yes; changed = true }
                if tv.autocapitalizationType != .sentences { tv.autocapitalizationType = .sentences; changed = true }
                if #available(iOS 17.0, *), tv.inlinePredictionType != .yes { tv.inlinePredictionType = .yes; changed = true }
                if changed { tv.reloadInputViews() }
            }
        }
    }
}

private extension UITextView {
    /// Champ de message du composer : le TextField SwiftUI ne transmet pas toujours son libellé au UITextView,
    /// on remonte donc les vues parentes à la recherche du libellé « Message … ».
    var isComposerField: Bool {
        var v: UIView? = superview
        for _ in 0..<6 {
            if v?.accessibilityLabel?.hasPrefix("Message") == true { return true }
            v = v?.superview
        }
        return false
    }
}

/// Height of the list of suggestions: the rows it holds, up to a limit that leaves the composer on
/// screen. A row follows its line of text (36 pt at the default size).
enum MobileTriggerMenuHeight {
    static func of(rows: Int, line: CGFloat, large: Bool) -> CGFloat {
        min(large ? 360 : 288, CGFloat(rows) * max(36, line) + 16)
    }

    struct Frame: ViewModifier {
        let rows: Int
        @Environment(\.dynamicTypeSize) private var typeSize
        private let points = TextPoints()

        func body(content: Content) -> some View {
            content.frame(height: MobileTriggerMenuHeight.of(rows: rows, line: points(12) * 1.25, large: typeSize.isAccessibilitySize))
        }
    }
}
