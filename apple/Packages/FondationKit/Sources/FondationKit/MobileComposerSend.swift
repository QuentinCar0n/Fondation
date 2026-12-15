import Foundation

/// Envoi depuis le composer iOS, même règle que le Mac (`ComposerSendTarget`), comme T3 :
/// dans un thread, le provider du thread gagne tant que l'utilisateur n'a pas choisi lui-même un modèle
/// pour CE thread. La préférence de modèle globale (`fondation.mobile.model`) ne compte que pour un brouillon.
public enum MobileComposerSend {
    public struct Plan: Equatable, Sendable {
        /// Provider passé à `createThread` (brouillon) ou à `send_turn` (thread existant).
        public let provider: String
        /// Modèle forcé, nil = celui du thread.
        public let model: String?
        public init(provider: String, model: String?) {
            self.provider = provider
            self.model = model
        }
    }

    /// Clé du choix explicite : id du thread, ou "draft" pour un nouveau thread.
    public static func pickKey(threadId: String?) -> String { threadId ?? "draft" }

    public static func pickedExplicitly(pickedFor: String?, threadId: String?) -> Bool {
        pickedFor != nil && pickedFor == pickKey(threadId: threadId)
    }

    /// Provider d'un brouillon : celui du projet s'il est disponible, sinon le premier provider disponible.
    public static func draftProvider(projectDefault: String?, providers: [ProviderInstanceStatus]) -> String {
        let live = providers.filter(\.available)
        if let p = projectDefault, live.contains(where: { $0.instanceId == p }) { return p }
        return live.first?.instanceId ?? projectDefault ?? providers.first?.instanceId ?? "replay"
    }

    /// - Parameters:
    ///   - threadId / threadProvider: thread ouvert (nil sur un brouillon).
    ///   - preferredModel: préférence de modèle enregistrée (vide = aucune).
    ///   - pickedFor: clé (`pickKey`) du dernier choix fait dans le sélecteur.
    public static func plan(
        threadId: String?,
        threadProvider: String?,
        preferredModel: String,
        pickedFor: String?,
        projectDefaultProvider: String?,
        providers: [ProviderInstanceStatus]
    ) -> Plan {
        let draft = draftProvider(projectDefault: projectDefaultProvider, providers: providers)
        let picked = preferredModel.isEmpty ? nil : preferredModel
        // Brouillon : le modèle choisi décide du provider (s'il est disponible), sinon le provider du projet.
        guard let threadId, let threadProvider else {
            let t = ComposerSendTarget.resolve(threadProvider: nil, pickedModel: picked, pickedExplicitly: true,
                                               providers: providers, draftProvider: draft)
            // Modèle d'un provider absent : on ne l'envoie pas au provider de repli.
            let modelOK = t.model != nil && picked.map { ComposerSendTarget.provider(of: $0, in: providers) == t.provider } == true
            return Plan(provider: t.provider, model: modelOK ? t.model : nil)
        }
        let t = ComposerSendTarget.resolve(threadProvider: threadProvider, pickedModel: picked,
                                           pickedExplicitly: pickedExplicitly(pickedFor: pickedFor, threadId: threadId),
                                           providers: providers, draftProvider: draft)
        return Plan(provider: t.provider, model: t.model)
    }

    /// Options du tour (`send_turn.model_options`), même règle que le Mac (`ComposerTurnOptions`) :
    /// l'effort part toujours, Thinking seulement quand le modèle montré par le sélecteur est un modèle
    /// Claude ou Cursor (T3 n'affiche l'interrupteur Thinking que pour eux).
    /// - Parameters:
    ///   - shownModel: modèle affiché par le sélecteur (`shownModel`), nil si aucun.
    ///   - shownModelProvider: nom du provider de ce modèle dans la liste du sélecteur ("Claude", "Replay"...).
    public static func turnOptions(effort: String, thinking: Bool, shownModel: String?,
                                   shownModelProvider: String?) -> (effort: String?, thinking: Bool?) {
        let level = TurnModelOptionsPayload.effortLevels.contains(effort) ? effort : nil
        let provider = shownModelProvider ?? (shownModel?.lowercased().hasPrefix("claude") == true ? "Claude" : nil)
        return (level, TurnModelOptionsPayload.supportsThinking(providerName: provider) ? thinking : nil)
    }

    /// Fast Mode et Agent (T3 ThreadSettingsSheet : descripteurs du modèle, comme `ComposerTurnOptions` du Mac) :
    /// `fastMode` seulement pour un modèle qui l'a, `agent` = choix s'il fait partie des agents du modèle,
    /// sinon le premier ; nil sans agents.
    public static func fastAndAgent(fast: Bool, supportsFast: Bool, agentPick: String,
                                    agents: [String]) -> (fastMode: Bool?, agent: String?) {
        let agent = agents.isEmpty ? nil : (agents.contains(agentPick) ? agentPick : agents.first)
        return (supportsFast ? fast : nil, agent)
    }

    /// Modèle montré par le sélecteur : dans un thread, celui du thread sauf choix explicite ; sinon la préférence.
    public static func shownModel(
        threadId: String?,
        threadProvider: String?,
        threadModel: String?,
        preferredModel: String,
        pickedFor: String?,
        providers: [ProviderInstanceStatus]
    ) -> String? {
        let picked = preferredModel.isEmpty ? nil : preferredModel
        guard threadId != nil, threadProvider != nil else { return picked }
        return ComposerSendTarget.displayModel(picked: picked,
                                               pickedExplicitly: pickedExplicitly(pickedFor: pickedFor, threadId: threadId),
                                               threadProvider: threadProvider, threadModel: threadModel, providers: providers)
    }
}
