import SwiftUI

/// Text of the main composer (UI stability).
///
/// It used to be a `@State` of `FondationMacRootView`, so every keystroke re-evaluated the whole
/// window. The root now holds this model as `@State` and reads `text` at body time only inside the
/// composer subtree (`ComposerShell` evaluates the composer in its own `body`) and the sidebar draft
/// row (`IsolatedSubtree`). Everything else in the root (send, per-thread drafts, slash commands,
/// stash, dictation, "add to chat") reads or writes it from action closures, at call time.
@MainActor
@Observable
final class ComposerDraftModel {
    var text = ""
}
