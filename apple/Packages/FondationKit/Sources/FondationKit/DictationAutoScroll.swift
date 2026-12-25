#if os(macOS)
import AppKit

// Dictée (#20) sur le Mac : le texte dicté remplace le contenu du composer, qui ne grandit que jusqu'à
// 8 lignes puis défile. Posé par le code, ce texte laissait l'éditeur là où il était : les derniers mots
// restaient sous le bord. Le champ qui reçoit la dictée est gardé en mémoire : il est suivi même si une
// autre fenêtre ou une autre app passe devant. Après chaque mise à jour, il glisse jusqu'à la fin (sans
// animation sous Réduire les animations). L'utilisateur qui remonte pour relire n'est plus suivi, et le
// suivi reprend dès qu'il revient en bas.
@MainActor
public enum DictationAutoScroll {
    /// Field the dictation writes into. The editor (NSTextView) is shared by all the fields of a window, so
    /// the field is the one to keep: `currentEditor()` is nil when another field has taken the editor.
    private static weak var field: NSTextField?
    /// End of the text at the last glide. The view that still shows it is followed: the text that came since,
    /// below it, is new and was never scrolled away by the user.
    private static var followedEnd: CGFloat = .infinity
    /// Running animation: the view is not at the end yet, but it is still followed. Stepped here rather than
    /// by `animator()`, so that a new text or the user's wheel takes over at once from the real position.
    private static var animation: Timer?
    private static var wheelMonitor: Any?
    private static let duration = 0.22

    /// A dictation starts in the composer of the front window: remember its field, and give it the focus when
    /// no other field has it (only a field being edited can scroll). A click in an answer selects a text that
    /// nobody writes in: it does not keep the focus. The caret goes to the end.
    public static func begin(in window: NSWindow? = NSApp.keyWindow ?? NSApp.mainWindow) {
        guard let window else { return }
        followedEnd = 0 // the first words bring the end into view, wherever the draft was scrolled
        stopAnimation()
        if let f = composerField(in: window) { field = f; return }
        guard (window.firstResponder as? NSText)?.isEditable != true, let root = window.contentView,
              let f = find(under: root, isMessageField) ?? find(under: root, isComposer) else { return }
        field = f
        window.makeFirstResponder(f)
        f.currentEditor()?.selectedRange = NSRange(location: (f.stringValue as NSString).length, length: 0)
    }

    /// A window that opens gives the focus to its composer, and AppKit then selects the whole draft: the first key would
    /// replace it (#16). The caret goes to the end of the draft instead. True once a draft is being edited.
    @discardableResult
    public static func keepOpenedDraft(in window: NSWindow) -> Bool {
        guard let editor = composerField(in: window)?.currentEditor() else { return false }
        let end = (editor.string as NSString).length
        guard end > 0 else { return false }
        if editor.selectedRange == NSRange(location: 0, length: end) { editor.selectedRange = NSRange(location: end, length: 0) }
        return true
    }

    /// The same for the window that comes on screen now: the focus arrives a few frames after the composer. It looks for
    /// three seconds at most and acts once, so a person who selects all the draft keeps the selection.
    public static func keepOpenedDraft() async {
        for _ in 0..<60 {
            if NSApp.windows.contains(where: { $0.isVisible && keepOpenedDraft(in: $0) }) { return }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
    }

    /// Applique `update` (nouveau texte dicté) puis ramène l'éditeur à la fin s'il y était.
    public static func follow(_ update: () -> Void) {
        let candidate = target()
        let before = candidate?.stringValue
        let atEnd = candidate.map(follows) ?? false
        update()
        guard let candidate, let before, atEnd else { return }
        settle(candidate, before: before, tries: 8)
    }

    /// SwiftUI writes the new text a little later: wait for it, a few frames at most. A field whose text does
    /// not change is not the one being dictated into.
    private static func settle(_ f: NSTextField, before: String, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) {
            guard let editor = f.currentEditor() as? NSTextView else { return }
            guard editor.string != before else {
                if tries > 0 { settle(f, before: before, tries: tries - 1) } else if field === f { field = nil }
                return
            }
            if field !== f { field = f }
            watchWheel()
            glide(editor)
            // The editor gets its new height, and the composer its new lines, just after the text.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if follows(f), let editor = f.currentEditor() as? NSTextView { glide(editor) }
            }
        }
    }

    // MARK: Field

    private static func target() -> NSTextField? {
        if let f = field, f.window != nil, f.currentEditor() != nil { return f }
        let front = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 }
        return (front + NSApp.windows).lazy.compactMap(composerField).first
    }

    /// The composer being edited in `window`.
    private static func composerField(in window: NSWindow) -> NSTextField? {
        guard let editor = window.firstResponder as? NSTextView, editor.isEditable,
              let f = editor.delegate as? NSTextField, isComposer(f) else { return nil }
        return f
    }

    /// The person writes in the composer this take writes to: Esc is for the take there, and nowhere else (#18).
    /// Until the first words, the composer is told apart from the field of a card by its name.
    public static func isEdited(in window: NSWindow) -> Bool {
        guard let edited = composerField(in: window) else { return false }
        if let field, field.window === window { return edited === field }
        return isMessageField(edited) || window.contentView.flatMap { find(under: $0, isMessageField) } == nil
    }

    /// Label « Message … », or a field on several lines that is not a search: SwiftUI does not always give
    /// its label to the AppKit field (same rule as ComposerAutocomplete).
    private static func isComposer(_ f: NSTextField) -> Bool {
        if isMessageField(f) { return true }
        guard f.isEditable, !(f is NSSearchField), let cell = f.cell else { return false }
        return cell.wraps && !cell.usesSingleLineMode
    }

    /// The composer by its name. Looked for first: a question card above the composer has its own field on
    /// several lines.
    private static func isMessageField(_ f: NSTextField) -> Bool {
        f.accessibilityLabel()?.hasPrefix("Message") == true || f.accessibilityIdentifier() == "fd.composer.field"
    }

    private static func find(under view: NSView, _ matches: (NSTextField) -> Bool) -> NSTextField? {
        if let f = view as? NSTextField, matches(f), !f.isHiddenOrHasHiddenAncestor { return f }
        for sub in view.subviews { if let f = find(under: sub, matches) { return f } }
        return nil
    }

    // MARK: Position

    private static func follows(_ f: NSTextField) -> Bool {
        guard let editor = f.currentEditor() as? NSTextView, let clip = clip(editor) else { return false }
        return animation != nil || clip.documentVisibleRect.maxY >= min(followedEnd, editor.frame.maxY) - 4
    }

    /// The editor of a field sits in a bare clip view, with no scroll view around it.
    private static func clip(_ editor: NSTextView) -> NSClipView? { editor.superview as? NSClipView }

    private static func glide(_ editor: NSTextView) {
        guard let clip = clip(editor) else { return }
        followedEnd = editor.frame.maxY
        var bounds = clip.bounds
        bounds.origin.y = max(0, editor.frame.maxY - bounds.height)
        let end = clip.constrainBoundsRect(bounds).origin
        guard abs(end.y - clip.bounds.origin.y) > 0.5 else { stopAnimation(); return }
        guard !FMotion.reduced else {
            clip.setBoundsOrigin(end)
            return
        }
        let start = clip.bounds.origin.y, began = Date()
        animation?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak clip] _ in
            MainActor.assumeIsolated {
                guard let clip else { stopAnimation(); return }
                let t = min(1, Date().timeIntervalSince(began) / duration)
                let eased = 1 - pow(1 - t, 3)
                clip.setBoundsOrigin(NSPoint(x: end.x, y: start + (end.y - start) * eased))
                if t >= 1 { stopAnimation() }
            }
        }
        animation = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func stopAnimation() { animation?.invalidate(); animation = nil }

    /// The user scrolls the field: the animation stops where it is, and the position decides again.
    private static func watchWheel() {
        guard wheelMonitor == nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            MainActor.assumeIsolated {
                guard animation != nil, event.scrollingDeltaY > 0, let f = field, event.window === f.window,
                      let editor = f.currentEditor() as? NSTextView, let clip = clip(editor),
                      clip.bounds.contains(clip.convert(event.locationInWindow, from: nil)) else { return }
                stopAnimation()
            }
            return event
        }
    }
}
#endif
