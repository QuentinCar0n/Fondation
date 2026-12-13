import Foundation

/// Provider et modèle d'un envoi depuis le composer, comme T3 : dans un thread existant, le composer
/// part du modèle du thread (`currentModelSelection: thread.modelSelection`). Changer de provider
/// (handoff) n'arrive que si l'utilisateur a lui-même choisi un modèle d'un autre provider disponible.
/// Sans ce choix, l'envoi garde le provider du thread et ne force aucun modèle.
public enum ComposerSendTarget {
    public struct Target: Equatable, Sendable {
        public let provider: String
        public let model: String?
        public init(provider: String, model: String?) {
            self.provider = provider
            self.model = model
        }
    }

    /// - Parameters:
    ///   - threadProvider: provider du thread ouvert, nil sur un brouillon.
    ///   - pickedModel: modèle affiché dans le sélecteur (préférence par défaut ou choix).
    ///   - pickedExplicitly: l'utilisateur a choisi ce modèle dans le sélecteur pour ce thread.
    ///   - providers: providers du démon (seuls les disponibles comptent).
    ///   - draftProvider: provider par défaut d'un brouillon.
    public static func resolve(
        threadProvider: String?,
        pickedModel: String?,
        pickedExplicitly: Bool,
        providers: [ProviderInstanceStatus],
        draftProvider: String
    ) -> Target {
        let model = pickedModel.flatMap { $0.isEmpty || $0 == "Default" ? nil : $0 }
        guard let threadProvider else {
            return Target(provider: model.flatMap { provider(of: $0, in: providers) } ?? draftProvider, model: model)
        }
        guard pickedExplicitly, let model else { return Target(provider: threadProvider, model: nil) }
        // Modèle d'un provider absent ou désactivé : on ne change rien plutôt que d'envoyer ailleurs.
        guard let p = provider(of: model, in: providers) else { return Target(provider: threadProvider, model: nil) }
        return Target(provider: p, model: model)
    }

    /// Modèle affiché par le sélecteur du composer dans un thread existant, comme T3
    /// (`thread.modelSelection`) : le choix de l'utilisateur pour ce thread, sinon le modèle du thread,
    /// sinon le modèle par défaut de son provider. nil hors thread (le brouillon garde sa préférence).
    public static func displayModel(
        picked: String?,
        pickedExplicitly: Bool,
        threadProvider: String?,
        threadModel: String?,
        providers: [ProviderInstanceStatus]
    ) -> String? {
        if pickedExplicitly, let picked { return picked }
        guard let threadProvider else { return picked }
        if let threadModel, !threadModel.isEmpty { return threadModel }
        return providers.first { $0.instanceId == threadProvider }?.defaultModel ?? picked
    }

    /// Provider disponible qui sert ce modèle : liste de modèles du démon, puis famille par préfixe.
    public static func provider(of model: String, in providers: [ProviderInstanceStatus]) -> String? {
        let live = providers.filter(\.available)
        if let p = live.first(where: { $0.models.contains { $0.id == model } }) { return p.instanceId }
        let kind: String? = model.hasPrefix("claude-") ? "claude" : (model.hasPrefix("gpt-") ? "codex" : nil)
        guard let kind else { return nil }
        return live.first { $0.driverKind == kind }?.instanceId
    }
}
