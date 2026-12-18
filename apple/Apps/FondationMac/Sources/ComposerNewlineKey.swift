import AppKit
import SwiftUI

extension View {
    /// T3 composer: with the "Enter" send setting, ⇧Enter inserts a line break instead of sending.
    /// A vertical SwiftUI TextField submits on every Return (⇧ included), so ⇧Return is caught here first.
    /// With the "⌘ + Enter" setting, plain Enter already inserts a line break (onSubmit) and ⌘Enter sends.
    func composerShiftReturnNewline(text: Binding<String>) -> some View {
        onKeyPress(.return, phases: .down) { press in
            guard press.modifiers.contains(.shift), !press.modifiers.contains(.command) else { return .ignored }
            ComposerCaret.insertNewline(into: text)
            return .handled
        }
    }
}

@MainActor
enum ComposerCaret {
    /// Line break at the caret of the focused field editor, replacing the selection, as typing
    /// does. Appended at the end only when no editor has focus (UI audit Mac #1).
    static func insertNewline(into text: Binding<String>) {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable {
            editor.insertNewlineIgnoringFieldEditor(nil)
        } else {
            text.wrappedValue += "\n"
        }
    }
}

/// Auto-complétion du système dans le champ de message : prédictions en ligne (texte gris, Tab pour
/// accepter), complétion et correction automatiques, vérification d'orthographe. Le TextField SwiftUI
/// n'expose pas ces réglages : on les pose sur l'éditeur de champ (NSTextView) au début de l'édition,
/// seulement pour le composer (libellé d'accessibilité « Message … »), pas pour les champs de recherche.
@MainActor
enum ComposerAutocomplete {
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(forName: NSControl.textDidBeginEditingNotification, object: nil, queue: .main) { n in
            guard let field = n.object as? NSTextField,
                  let editor = n.userInfo?["NSFieldEditor"] as? NSTextView else { return }
            MainActor.assumeIsolated {
                // Composer : libellé « Message … », ou champ multi-ligne (TextField vertical) qui n'est pas une recherche.
                let multiline = field.cell.map { $0.wraps && !$0.usesSingleLineMode } ?? false
                let isComposer = field.accessibilityLabel()?.hasPrefix("Message") == true || (multiline && !(field is NSSearchField))
                editor.inlinePredictionType = isComposer ? .yes : .default
                guard isComposer else { return }
                editor.isAutomaticTextCompletionEnabled = true
                editor.isContinuousSpellCheckingEnabled = true
                editor.isAutomaticSpellingCorrectionEnabled = true
            }
        }
    }
}
