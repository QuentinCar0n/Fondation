import AppKit

// Dictée (#20) sur le Mac : le texte dicté remplace le contenu du composer, qui ne grandit que jusqu'à
// 8 lignes puis défile. Posé par le code, ce texte laissait l'éditeur là où il était : les derniers mots
// restaient sous le bord. Avant chaque mise à jour, on note si l'éditeur montre la fin ; après, s'il la
// montrait, il y revient. L'utilisateur qui remonte pour relire n'est donc plus suivi, et le suivi
// reprend dès qu'il revient en bas.
@MainActor
enum DictationAutoScroll {
    /// Éditeur du composer (libellé d'accessibilité « Message … ») quand il a le focus.
    private static func composerEditor() -> NSTextView? {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable,
              (editor.delegate as? NSTextField)?.accessibilityLabel()?.hasPrefix("Message") == true else { return nil }
        return editor
    }

    /// Applique `update` (nouveau texte dicté) puis ramène l'éditeur à la fin s'il y était.
    static func follow(_ update: () -> Void) {
        let editor = composerEditor()
        let atEnd = editor.map(showsEnd) ?? false
        update()
        guard atEnd else { return }
        // Après la mise à jour du champ par SwiftUI et la mise en page du nouveau texte.
        DispatchQueue.main.async {
            guard let tv = composerEditor() else { return }
            tv.scrollRangeToVisible(NSRange(location: (tv.string as NSString).length, length: 0))
        }
    }

    private static func showsEnd(_ tv: NSTextView) -> Bool {
        guard let clip = tv.enclosingScrollView?.contentView else { return true }
        return clip.documentVisibleRect.maxY >= tv.bounds.maxY - 4
    }
}
