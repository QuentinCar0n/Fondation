import FondationKit
import Observation

/// Choix "worktree précédent" du brouillon : consommé à la création
/// du thread, qui est alors lié au worktree existant (`bindWorktree`).
@MainActor @Observable
final class PreviousWorktreeChoice {
    static let shared = PreviousWorktreeChoice()
    var picked: PreviousWorktreeCandidate?
}
