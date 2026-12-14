import Foundation
#if os(iOS)
import SwiftUI
import UIKit
#endif

// [threads-B2] Liens enrichis d'une réponse (T3 ThreadFeed.tsx fileContextMenu, lib/enrichedLinkPresentation.ts) :
// - `$nom` d'un skill connu devient un lien (enrichedSkillLinkRegex) ; menu titré par le nom du skill,
//   « View instructions » (grisé sans fichier d'instructions) et « Copy skill » (copie `$nom`).
// - lien de fil (`fondation://thread/<id>`, T3 `t3-thread://`) : menu titré par le titre du fil (« Thread »
//   à défaut), « Open thread » et « Copy link ».
// - adresse locale de la machine (localhost, 127.0.0.1) : menu titré par l'adresse, « Open on this device »
//   et « Copy link ».

public enum MarkdownSkillReferences {
    /// Skills connus (nom -> chemin du fichier d'instructions, vide s'il n'y en a pas), alimenté par le catalogue
    /// du composer. Lu par le rendu Markdown iOS.
    nonisolated(unsafe) public static var skills: [String: String] = [:] { didSet { version &+= 1 } }
    nonisolated(unsafe) public static var version = 0

    public static let scheme = "fondation-skill"

    public static func url(for name: String) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.path = name
        return c.url
    }

    public static func name(of url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        let n = url.path.isEmpty ? (URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? "") : url.path
        return n.isEmpty ? nil : n
    }

    /// enrichedSkillInstructionsPath : un chemin local, jamais une URL.
    public static func instructionsPath(_ name: String) -> String? {
        guard let p = skills[name], !p.isEmpty, p.range(of: "^[a-z][a-z0-9+.-]*://", options: [.regularExpression, .caseInsensitive]) == nil
        else { return nil }
        return p
    }

    /// Plages `$nom` des skills connus (pas précédé d'un mot ni d'un autre symbole monétaire).
    public static func mentions(in text: String) -> [(range: NSRange, name: String)] {
        guard !skills.isEmpty, text.contains("$") else { return [] }
        let names = skills.keys.sorted { $0.count > $1.count }.map { NSRegularExpression.escapedPattern(for: $0) }
        guard let re = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_$-])\\$(\(names.joined(separator: "|")))(?![A-Za-z0-9_-])")
        else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ($0.range, ns.substring(with: $0.range(at: 1))) }
    }
}

public enum MarkdownThreadLinks {
    /// Titre d'un fil connu (fourni par l'app), pour titrer le menu.
    nonisolated(unsafe) public static var title: ((String) -> String?)?

    /// Id du fil d'un lien `fondation://thread/<id>`.
    /// Ouverture d'un fil par l'app (pile de navigation) ; sans elle, `openURL` de l'environnement.
    @MainActor public static var open: ((String) -> Void)?

    public static func threadId(of url: URL) -> String? {
        guard url.scheme == "fondation", url.host == "thread" else { return nil }
        let id = url.pathComponents.dropFirst().first ?? ""
        return id.isEmpty ? nil : id
    }

    public static func url(for threadId: String) -> URL? { URL(string: "fondation://thread/\(threadId)") }

    /// T3 deviceLoopbackUrl : http(s) vers la boucle locale de la machine.
    public static func isLoopback(_ url: URL) -> Bool {
        guard let s = url.scheme?.lowercased(), s == "http" || s == "https", let h = url.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(h) || h.hasSuffix(".localhost")
    }
}

#if os(iOS)
extension SelectableMarkdownTextIOS.Coordinator {
    /// [threads-B2] Menus d'appui long des liens de skill, de fil et d'adresse locale (T3 ThreadFeed.tsx 3899-3936).
    static func threadB2Menu(for url: URL, openURL: OpenURLAction?) -> UIMenu? {
        let copy: (String) -> Void = { text in
            UIPasteboard.general.string = text
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        if let name = MarkdownSkillReferences.name(of: url) {
            let path = MarkdownSkillReferences.instructionsPath(name)
            let view = UIAction(title: "View instructions", image: UIImage(systemName: "doc.text"),
                                attributes: path == nil ? .disabled : []) { _ in
                if let path { FileLinkCommands.post(.openInFileViewer, path: path) }
            }
            let copySkill = UIAction(title: "Copy skill", image: UIImage(systemName: "doc.on.doc")) { _ in copy("$" + name) }
            return UIMenu(title: name, children: [view, copySkill])
        }
        if let id = MarkdownThreadLinks.threadId(of: url) {
            let title = MarkdownThreadLinks.title?(id) ?? "Thread"
            let open = UIAction(title: "Open thread", image: UIImage(systemName: "bubble.left.and.bubble.right")) { _ in
                if let o = MarkdownThreadLinks.open { o(id) } else if let openURL { openURL(url) } else { UIApplication.shared.open(url) }
            }
            let copyLink = UIAction(title: "Copy link", image: UIImage(systemName: "link")) { _ in copy(url.absoluteString) }
            return UIMenu(title: title.isEmpty ? "Thread" : title, children: [open, copyLink])
        }
        if MarkdownThreadLinks.isLoopback(url) {
            let open = UIAction(title: "Open on this device", image: UIImage(systemName: "iphone")) { _ in
                if let openURL { openURL(url) } else { UIApplication.shared.open(url) }
            }
            let copyLink = UIAction(title: "Copy link", image: UIImage(systemName: "link")) { _ in copy(url.absoluteString) }
            return UIMenu(title: url.absoluteString, children: [open, copyLink])
        }
        return nil
    }
}
#endif
