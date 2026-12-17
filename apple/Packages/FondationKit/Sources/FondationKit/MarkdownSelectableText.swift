import SwiftUI

/// Sélection de texte dans une réponse (T3 `AssistantSelectionToolbar`) : la vue texte qui porte la
/// sélection la publie ici, avec sa plage, au lieu de la deviner par une copie du presse-papiers.
@MainActor public final class TimelineTextSelection {
    public static let shared = TimelineTextSelection()
    /// Texte sélectionné (nil si aucune sélection), appelé à chaque changement.
    public var onChange: ((String?) -> Void)?
    public private(set) var text: String?
    /// Plage sélectionnée dans la vue qui la porte (pour les tests et la citation).
    public private(set) var range: NSRange?
    #if os(macOS)
    weak var owner: NSTextView?
    #endif

    func update(_ text: String?, range: NSRange?) {
        let t = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = (t?.isEmpty ?? true) ? nil : t
        self.range = self.text == nil ? nil : range
        onChange?(self.text)
    }

    /// Efface la sélection affichée (après "Cite" ou "Ask in side chat").
    public func clear() {
        #if os(macOS)
        if let tv = owner { tv.setSelectedRange(NSRange(location: tv.selectedRange().location, length: 0)) }
        owner = nil
        #endif
        update(nil, range: nil)
    }
}

/// Construit le texte attribué AppKit / UIKit d'une ligne Markdown inline (gras, italique, `code`,
/// liens), avec les mêmes couleurs que le rendu SwiftUI.
enum MarkdownInlineAttributed {
    #if os(macOS)
    typealias PlatformFont = NSFont
    typealias PlatformColor = NSColor
    #endif

    #if os(macOS)
    static let textColor = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.886, alpha: 1) : NSColor(white: 0.1, alpha: 1)
    }
    static let codeBg = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.098, alpha: 1) : NSColor(white: 0.94, alpha: 1)
    }
    static let codeFg = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.86, alpha: 1) : NSColor(white: 0.15, alpha: 1)
    }

    static func make(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor? = nil,
                     strike: Bool = false) -> NSAttributedString {
        let parsed = (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        )) ?? AttributedString(s)
        let out = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = size * 0.43
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            var attrs: [NSAttributedString.Key: Any] = [.font: base, .foregroundColor: color ?? textColor, .paragraphStyle: para]
            if let intent = run.inlinePresentationIntent {
                var font = base
                if intent.contains(.stronglyEmphasized) { font = NSFont.systemFont(ofSize: size, weight: .semibold) }
                if intent.contains(.emphasized) {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                }
                if intent.contains(.code) {
                    font = NSFont.monospacedSystemFont(ofSize: size - 1.5, weight: .regular)
                    attrs[.backgroundColor] = codeBg
                    attrs[.foregroundColor] = codeFg
                }
                if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                attrs[.font] = font
            }
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = NSColor(FondationPalette.workingBlue)
            }
            if strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            out.append(NSAttributedString(string: piece, attributes: attrs))
        }
        return out
    }
    #endif
}

#if os(macOS)
/// Texte d'une réponse rendu par un `NSTextView` non éditable : sélection exposée (plage et texte,
/// pour "Cite"), clic sur les liens (même routage que `MarkdownView`), et menu contextuel T3 sur un
/// lien de fichier (Preview media, Open, Open diff, Open in integrated browser, Reveal in Finder,
/// Download, Copy relative path, Copy full path).
struct SelectableMarkdownText: NSViewRepresentable {
    let text: NSAttributedString
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> LinkMenuTextView {
        let tv = LinkMenuTextView(frame: .zero)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = true
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = false
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        tv.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        tv.delegate = context.coordinator
        tv.setAccessibilityRole(.textArea)
        tv.setAccessibilityLabel("Response text")
        return tv
    }

    func updateNSView(_ tv: LinkMenuTextView, context: Context) {
        context.coordinator.openURL = openURL
        if tv.textStorage?.isEqual(to: text) != true {
            tv.textStorage?.setAttributedString(text)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView tv: LinkMenuTextView, context: Context) -> CGSize? {
        let width = max(1, proposal.width ?? 600)
        guard let container = tv.textContainer, let lm = tv.layoutManager else { return nil }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: container)
        let used = lm.usedRect(for: container)
        let size = CGSize(width: width, height: ceil(used.height))
        if tv.frame.size != size { tv.setFrameSize(size) }
        return size
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var openURL: OpenURLAction?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            guard let url else { return false }
            // Schéma non autorisé (fondation://auth, autre app) : clic absorbé, rien ne s'ouvre.
            guard MarkdownView.isAllowedLink(url) else { return true }
            guard let openURL else { return false }
            openURL(url)
            return true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            let r = tv.selectedRange()
            let sel = TimelineTextSelection.shared
            if r.length > 0 {
                if let other = sel.owner, other !== tv {
                    other.setSelectedRange(NSRange(location: other.selectedRange().location, length: 0))
                }
                sel.owner = tv
                let s = (tv.string as NSString).substring(with: r)
                sel.update(s, range: r)
            } else if sel.owner === tv {
                sel.owner = nil
                sel.update(nil, range: nil)
            }
        }
    }
}

/// `NSTextView` dont le menu contextuel, sur un lien de fichier, est celui de T3.
final class LinkMenuTextView: NSTextView {
    override var acceptsFirstResponder: Bool { true }

    /// Chemin du lien de fichier à l'index, sinon nil.
    func filePath(at index: Int) -> String? {
        guard let storage = textStorage, index >= 0, index < storage.length else { return nil }
        let value = storage.attribute(.link, at: index, effectiveRange: nil)
        let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
        return url.flatMap(MarkdownView.filePath(for:))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        var index = characterIndexForInsertion(at: point)
        if filePath(at: index) == nil, index > 0, filePath(at: index - 1) != nil { index -= 1 }
        if filePath(at: index) == nil { index = selectedRange().location }
        return fileMenu(at: index) ?? super.menu(for: event)
    }

    /// Menu ouvert au clavier ou par VoiceOver (AXShowMenu) : celui du lien sélectionné, sous le lien.
    override func accessibilityPerformShowMenu() -> Bool {
        let r = selectedRange()
        guard let menu = fileMenu(at: r.location), let lm = layoutManager, let tc = textContainer else {
            return super.accessibilityPerformShowMenu()
        }
        let glyphs = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: glyphs, in: tc)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY + 2), in: self)
        }
        return true
    }

    private func fileMenu(at index: Int) -> NSMenu? {
        guard let path = filePath(at: index) else { return nil }
        let menu = NSMenu(title: "File options for \(path)")
        menu.allowsContextMenuPlugIns = false
        for item in FileLinkCommands.fileMenu(for: path) {
            let mi = NSMenuItem(title: item.title, action: #selector(runFileCommand(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = ["command": item.command.rawValue, "path": path]
            menu.addItem(mi)
        }
        return menu
    }

    @objc private func runFileCommand(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let raw = info["command"], let cmd = FileLinkCommand(rawValue: raw), let path = info["path"] else { return }
        FileLinkCommands.post(cmd, path: path)
    }
}
#endif
