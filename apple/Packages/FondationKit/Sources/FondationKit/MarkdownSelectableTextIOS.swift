#if os(iOS)
import SwiftUI
import UIKit

public extension Notification.Name {
    /// Objet : String. "Cite" du menu de sélection d'une réponse (T3 iOS `onCiteText`,
    /// ThreadFeed.tsx) : le texte sélectionné part en citation au-dessus du composer.
    static let fondationCiteText = Notification.Name("fondation.cite.text")
}

public extension FileLinkCommands {
    /// Menu d'appui long d'un lien de fichier sur iOS, dans l'ordre de T3 iOS (fileChipMenu.ts) :
    /// Copy full path, Copy relative path, Open in file viewer, puis Save image / Share pour un média.
    static func mobileFileMenu(for path: String) -> [(title: String, command: FileLinkCommand)] {
        var items: [(String, FileLinkCommand)] = [("Copy full path", .copyFullPath), ("Copy relative path", .copyRelativePath)]
        items.append(("Open in file viewer", .openInFileViewer))
        if isMedia(path) {
            let video = ["mp4", "mov", "m4v", "webm"].contains(ext(path))
            items.append((video ? "Save video" : "Save image", .saveMedia))
            items.append(("Share", .download))
        } else {
            items.append(("Save or share", .download))
        }
        return items
    }
}

/// Construit le texte attribué UIKit d'une ligne Markdown inline, mêmes couleurs que le rendu SwiftUI.
enum MarkdownInlineAttributedIOS {
    static let textColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.886, alpha: 1) : UIColor(white: 0.1, alpha: 1) }
    static let codeBg = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.098, alpha: 1) : UIColor(white: 0.94, alpha: 1) }
    static let codeFg = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.86, alpha: 1) : UIColor(white: 0.15, alpha: 1) }

    @MainActor static let cache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 8_000
        return c
    }()

    @MainActor static func cached(_ s: String, size: CGFloat, weight: UIFont.Weight = .regular, muted: Bool = false) -> NSAttributedString {
        let key = "ios\(size)|\(weight.rawValue)|\(muted)|\(s)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let a = make(s, size: size, weight: weight, muted: muted)
        cache.setObject(a, forKey: key)
        return a
    }

    static func make(_ s: String, size: CGFloat, weight: UIFont.Weight, muted: Bool) -> NSAttributedString {
        let parsed = (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        )) ?? AttributedString(s)
        let out = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = size * 0.43
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        let color: UIColor = muted ? .secondaryLabel : textColor
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            var attrs: [NSAttributedString.Key: Any] = [.font: base, .foregroundColor: color, .paragraphStyle: para]
            if let intent = run.inlinePresentationIntent {
                var font = base
                if intent.contains(.stronglyEmphasized) { font = UIFont.systemFont(ofSize: size, weight: .semibold) }
                if intent.contains(.emphasized), let d = font.fontDescriptor.withSymbolicTraits(.traitItalic) {
                    font = UIFont(descriptor: d, size: size)
                }
                if intent.contains(.code) {
                    font = UIFont.monospacedSystemFont(ofSize: size - 1.5, weight: .regular)
                    attrs[.backgroundColor] = codeBg
                    attrs[.foregroundColor] = codeFg
                }
                if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                attrs[.font] = font
            }
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = UIColor(FondationPalette.workingBlue)
            }
            if muted { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            out.append(NSAttributedString(string: piece, attributes: attrs))
        }
        return out
    }
}

/// Texte de réponse sélectionnable sur iOS (T3 iOS : texte natif sélectionnable de ThreadFeed) :
/// le menu de sélection ajoute "Cite" (T3 `onCiteText`), l'appui long sur un lien de fichier ouvre le
/// menu T3 (fileChipMenu.ts), un appui simple sur ce lien l'ouvre dans le visualiseur de fichiers.
struct SelectableMarkdownTextIOS: UIViewRepresentable {
    let text: NSAttributedString
    /// `openURL` de l'environnement : un lien de fichier passe par le `LinkHandler` de `MarkdownView`.
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        // TextKit 1 : même mise en page que `boundingRect`, utilisée pour la hauteur.
        let tv = UITextView(usingTextLayoutManager: false)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.dataDetectorTypes = []
        tv.linkTextAttributes = [:]
        tv.delegate = context.coordinator
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        context.coordinator.openURL = openURL
        if tv.attributedText != text { tv.attributedText = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        // Largeur non bornée (nil, infinie : mesure idéale d'un HStack) : largeur naturelle du texte, au plus l'écran.
        let screen = uiView.window?.windowScene?.screen.bounds.width ?? 430
        var w = proposal.width ?? .infinity
        if !w.isFinite {
            let natural = text.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                                            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).width
            w = min(ceil(natural), screen)
        }
        w = max(1, w)
        return CGSize(width: w, height: Self.height(of: text, width: w))
    }

    /// Hauteur mise en cache par (texte, largeur) : la remontée du fil ne remesure pas les lignes déjà vues.
    @MainActor static let heights: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 8_000
        return c
    }()

    @MainActor static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        let key = "\(Int(width * 2))|\(text.hash)|\(text.length)" as NSString
        if let h = heights.object(forKey: key) { return CGFloat(h.doubleValue) }
        let r = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                  options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let h = ceil(r.height)
        heights.setObject(NSNumber(value: Double(h)), forKey: key)
        return h
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate, @preconcurrency UIEditMenuInteractionDelegate {
        static let maxCitationLength = 8_000
        var openURL: OpenURLAction?

        func textView(_ tv: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0, let full = tv.text else { return nil }
            let selected = (full as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return nil }
            let cite = UIAction(title: "Cite", image: UIImage(systemName: "quote.opening")) { [weak tv] _ in
                // T3 ThreadFeed.tsx : au-delà de ASSISTANT_CITATION_MAX_TEXT_LENGTH (8 000), alerte "Quote is too long".
                guard selected.count <= Self.maxCitationLength else {
                    let alert = UIAlertController(title: "Quote is too long",
                                                  message: "Select up to 8,000 characters to cite.", preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default))
                    tv?.window?.rootViewController.map { root in
                        var top = root
                        while let p = top.presentedViewController { top = p }
                        top.present(alert, animated: true)
                    }
                    return
                }
                NotificationCenter.default.post(name: .fondationCiteText, object: selected)
                tv?.selectedRange = NSRange(location: range.location, length: 0)
            }
            // Texte non éditable : UIKit ne propose pas "Select All" ; on l'ajoute pour pouvoir citer tout un
            // paragraphe (au-delà de 8 000 caractères, Cite répond "Quote is too long").
            var extra: [UIMenuElement] = []
            if range.length < (full as NSString).length {
                extra.append(UIAction(title: "Select All", image: UIImage(systemName: "selection.pin.in.out")) { [weak self, weak tv] _ in
                    guard let self, let tv else { return }
                    tv.selectedRange = NSRange(location: 0, length: (tv.text as NSString).length)
                    // Le menu système vient de se fermer : on le rouvre sur la sélection complète, après son animation.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak tv] in
                        guard let self, let tv else { return }
                        self.presentMenu(in: tv)
                    }
                })
            }
            // T3 SelectableMarkdownText : "Read from here" lit la réponse depuis le début de la sélection.
            let fromHere = (full as NSString).substring(from: range.location)
            let read = UIAction(title: "Read from here", image: UIImage(systemName: "speaker.wave.2")) { [weak tv] _ in
                VoiceController.active?.speak(fromHere)
                tv?.selectedRange = NSRange(location: range.location, length: 0)
            }
            return UIMenu(children: [cite] + (VoiceController.active != nil ? [read] : []) + extra + suggestedActions)
        }

        /// Menu Cite / Copy rouvert par programme (après Select All) : UIEditMenuInteraction propre à la vue.
        private var menuInteraction: UIEditMenuInteraction?
        private weak var menuTextView: UITextView?

        func presentMenu(in tv: UITextView) {
            let interaction: UIEditMenuInteraction
            if let existing = menuInteraction, menuTextView === tv {
                interaction = existing
            } else {
                if let old = menuInteraction { menuTextView?.removeInteraction(old) }
                interaction = UIEditMenuInteraction(delegate: self)
                tv.addInteraction(interaction)
                menuInteraction = interaction
                menuTextView = tv
            }
            let visible = tv.convert(tv.window?.bounds ?? tv.bounds, from: nil).intersection(tv.bounds)
            let rect = tv.selectedTextRange.map { tv.firstRect(for: $0) } ?? .null
            let point = !rect.isNull && rect.intersects(visible) ? CGPoint(x: rect.midX, y: rect.minY)
                : CGPoint(x: visible.midX, y: visible.minY + 8)
            interaction.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
        }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                                 suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let tv = menuTextView else { return nil }
            let copy = UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak tv] _ in
                guard let tv, let text = tv.text else { return }
                UIPasteboard.general.string = (text as NSString).substring(with: tv.selectedRange)
            }
            return textView(tv, editMenuForTextIn: tv.selectedRange, suggestedActions: [copy])
        }

        func textView(_ tv: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content, MarkdownView.filePath(for: url) != nil, let openURL else {
                return defaultAction
            }
            return UIAction { _ in openURL(url) }
        }

        func textView(_ tv: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            guard case .link(let url) = textItem.content else { return UITextItem.MenuConfiguration(menu: defaultMenu) }
            guard let path = MarkdownView.filePath(for: url) else {
                // T3 EnrichedMarkdownText.tsx 352-362 : lien web, menu titré par l'adresse.
                let openURL = self.openURL
                let open = UIAction(title: "Open link", image: UIImage(systemName: "safari")) { _ in
                    if let openURL { openURL(url) } else { UIApplication.shared.open(url) }
                }
                let copy = UIAction(title: "Copy link", image: UIImage(systemName: "link")) { _ in
                    UIPasteboard.general.string = url.absoluteString
                }
                let share = UIAction(title: "Share link", image: UIImage(systemName: "square.and.arrow.up")) { [weak tv] _ in
                    let sheet = UIActivityViewController(activityItems: [url.absoluteString], applicationActivities: nil)
                    guard let root = tv?.window?.rootViewController else { return }
                    var top = root
                    while let p = top.presentedViewController { top = p }
                    sheet.popoverPresentationController?.sourceView = tv
                    top.present(sheet, animated: true)
                }
                return UITextItem.MenuConfiguration(menu: UIMenu(title: url.absoluteString, children: [open, copy, share]))
            }
            let openURL = self.openURL
            let actions = FileLinkCommands.mobileFileMenu(for: path).map { entry in
                UIAction(title: entry.title) { _ in
                    switch entry.command {
                    case .openInFileViewer:
                        if let openURL { openURL(url) } else { FileLinkCommands.post(.openInFileViewer, path: path) }
                    default: FileLinkCommands.post(entry.command, path: path)
                    }
                }
            }
            return UITextItem.MenuConfiguration(menu: UIMenu(title: path, children: actions))
        }
    }
}
#endif
