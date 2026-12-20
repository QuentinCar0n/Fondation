import Foundation

/// Provider et modèle d'un envoi depuis le composer : dans un thread existant, le composer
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
        let key = pickedModel.flatMap { $0.isEmpty || $0 == "Default" ? nil : $0 }
        let model = key.map { split($0).model }
        // A thread on an instance the daemon does not have (a removed account, a test agent such as
        // `replay`, issue #6) sends what the picker shows, like a draft: never the missing instance.
        if let threadProvider, isMissing(threadProvider, in: providers) {
            let picked = key.flatMap { provider(of: $0, in: providers) }
            return Target(provider: picked ?? draftProvider, model: picked == nil ? nil : model)
        }
        guard let threadProvider else {
            return Target(provider: key.flatMap { provider(of: $0, in: providers) } ?? draftProvider, model: model)
        }
        guard pickedExplicitly, let key, let model else { return Target(provider: threadProvider, model: nil) }
        // Modèle d'un provider absent ou désactivé : on ne change rien plutôt que d'envoyer ailleurs.
        guard let p = provider(of: key, in: providers) else { return Target(provider: threadProvider, model: nil) }
        return Target(provider: p, model: model)
    }

    /// Plusieurs comptes d'un même fournisseur servent les mêmes modèles. Le
    /// sélecteur garde l'id nu pour le premier compte qui sert un modèle et qualifie les autres :
    /// `"<instance_id>|<model>"`. L'envoi part alors avec `provider_instance_id` = ce compte.
    public static let instanceSeparator: Character = "|"

    /// `"claude-work|claude-opus-5-5"` donne (`claude-work`, `claude-opus-5-5`) ; un id nu donne (nil, id).
    public static func split(_ key: String) -> (instance: String?, model: String) {
        guard let i = key.firstIndex(of: instanceSeparator) else { return (nil, key) }
        let inst = String(key[..<i]), model = String(key[key.index(after: i)...])
        return inst.isEmpty || model.isEmpty ? (nil, key) : (inst, model)
    }

    /// Clé du sélecteur pour ce modèle servi par cette instance : id nu si l'instance est celle que
    /// `provider(of:)` choisit déjà pour ce modèle, sinon qualifiée.
    public static func key(instance: String, model: String, providers: [ProviderInstanceStatus]) -> String {
        let bare = split(model).model
        return provider(of: bare, in: providers) == instance ? bare : "\(instance)\(instanceSeparator)\(bare)"
    }

    /// Modèle affiché par le sélecteur du composer dans un thread existant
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
        guard let threadProvider, !isMissing(threadProvider, in: providers) else { return picked }
        if let threadModel, !threadModel.isEmpty { return key(instance: threadProvider, model: threadModel, providers: providers) }
        return providers.first { $0.instanceId == threadProvider }?.defaultModel ?? picked
    }

    /// The daemon lists providers and `instance` is not one of them. An empty list (not loaded
    /// yet) says nothing.
    public static func isMissing(_ instance: String, in providers: [ProviderInstanceStatus]) -> Bool {
        !providers.isEmpty && !providers.contains { $0.instanceId == instance }
    }

    /// Provider disponible qui sert ce modèle : liste de modèles du démon, puis famille par préfixe.
    public static func provider(of model: String, in providers: [ProviderInstanceStatus]) -> String? {
        let available = providers.filter(\.available)
        // Compte principal d'abord (`claude-default`, `codex-default`) : un id nu reste sur ce compte.
        let live = available.filter { $0.instanceId.hasSuffix("-default") } + available.filter { !$0.instanceId.hasSuffix("-default") }
        let parts = split(model)
        if let inst = parts.instance {
            return live.contains { $0.instanceId == inst } ? inst : nil
        }
        let model = parts.model
        if let p = live.first(where: { $0.models.contains { $0.id == model } }) { return p.instanceId }
        let kind: String? = model.hasPrefix("claude-") ? "claude" : (model.hasPrefix("gpt-") ? "codex" : nil)
        guard let kind else { return nil }
        return live.first { $0.driverKind == kind }?.instanceId
    }
}
