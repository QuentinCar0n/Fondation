import Foundation

/// Avis T3 "Branch changed from <branche du thread>" : la branche enregistrée sur le thread
/// diffère de la branche réellement extraite dans le checkout du projet.
///
/// L'avis ne s'affiche que sur des données sûres : jamais pendant le chargement, jamais pour un
/// chat sans projet, un dossier hors git, une HEAD détachée, un thread sans branche ou un thread
/// dans son propre worktree (son statut git ne décrit pas le checkout du projet).
public enum BranchChangeNotice {
    public struct Notice: Equatable, Sendable {
        /// Branche enregistrée sur le thread (là où il a tourné).
        public let from: String
        /// Branche extraite maintenant dans le checkout du projet.
        public let to: String
    }

    /// - Parameters:
    ///   - threadProjectId: projet du thread.
    ///   - threadBranch: branche enregistrée sur le thread.
    ///   - threadWorktreePath: worktree du thread (nil : checkout principal).
    ///   - status: statut git chargé, et le projet auquel il se rapporte.
    ///   - refs: branches chargées, et le projet auquel elles se rapportent.
    public static func evaluate(
        threadProjectId: String,
        threadBranch: String?,
        threadWorktreePath: String?,
        status: GitStatusInfo?,
        statusProjectId: String?,
        refs: [GitBranchRef],
        refsProjectId: String?
    ) -> Notice? {
        guard threadProjectId != Project.noProjectId else { return nil }
        guard (threadWorktreePath ?? "").isEmpty else { return nil }
        guard let from = threadBranch?.trimmingCharacters(in: .whitespaces), !from.isEmpty else { return nil }
        // Données encore en chargement ou d'un autre projet : rien.
        guard let status, statusProjectId == threadProjectId, refsProjectId == threadProjectId else { return nil }
        guard status.isRepo else { return nil }
        // HEAD détachée : pas de branche courante, pas d'avis.
        guard let to = status.branch?.trimmingCharacters(in: .whitespaces), !to.isEmpty else { return nil }
        guard from != to else { return nil }
        // La branche du thread doit exister localement : une valeur par défaut jamais extraite
        // (ancien démon qui notait "main" sur un dépôt en "master") n'est pas un vrai changement,
        // et "Restore branch" n'aurait rien à restaurer.
        guard refs.contains(where: { !$0.isRemote && $0.name == from }) else { return nil }
        return Notice(from: from, to: to)
    }

    /// Rejets persistants, par thread : la croix masque l'avis pour ce couple de branches.
    /// Un nouveau changement (autre branche extraite) fait réapparaître l'avis.
    public struct DismissalStore {
        public static let defaultsKey = "branchChangeNoticeDismissed"
        private let defaults: UserDefaults

        public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

        private static func value(_ n: Notice) -> String { "\(n.from)\n\(n.to)" }

        public func isDismissed(threadId: String, notice: Notice) -> Bool {
            let map = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
            return map[threadId] == Self.value(notice)
        }

        public func dismiss(threadId: String, notice: Notice) {
            var map = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
            map[threadId] = Self.value(notice)
            defaults.set(map, forKey: Self.defaultsKey)
        }
    }
}
