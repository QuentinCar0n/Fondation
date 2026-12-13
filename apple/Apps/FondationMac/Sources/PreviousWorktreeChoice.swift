import FondationKit
import Observation

/// Choix "worktree précédent" du brouillon (T3 ⌘⇧L ou ligne du menu Workspace) : consommé à la création
/// du thread, qui est alors lié au worktree existant (`bindWorktree`).
@MainActor @Observable
final class PreviousWorktreeChoice {
    static let shared = PreviousWorktreeChoice()
    var picked: PreviousWorktreeCandidate?
}
