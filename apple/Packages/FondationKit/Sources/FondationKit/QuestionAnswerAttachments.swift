import Foundation
import Observation
import SwiftUI

// [wave19] T3 QuestionAttachments.tsx : fichiers joints à la réponse libre d'une question (bouton
// « Add attachment », bande des pièces jointes, collage d'images). Les brouillons sont gardés par demande
// (T3 questionAttachmentDraftKey) et partent avec la réponse (`respond_user_input.attachments`, T3
// attachmentsByQuestionId). L'app iOS fournit le champ (collage natif, sélecteurs) par l'environnement ;
// sans lui la carte garde son champ texte simple.

@MainActor @Observable
public final class QuestionAnswerAttachments {
    public static let shared = QuestionAnswerAttachments()

    /// T3 PROVIDER_SEND_TURN_MAX_ATTACHMENTS.
    nonisolated public static let maxAttachments = 100

    /// Brouillons par demande.
    public private(set) var drafts: [String: [AssetRef]] = [:]

    public init() {}

    public func attachments(_ requestId: String) -> [AssetRef] { drafts[requestId] ?? [] }

    /// Ajoute ce qui tient sous la limite ; renvoie le nombre refusé (T3 appendComposerDraftAttachments).
    @discardableResult
    public func append(_ requestId: String, _ refs: [AssetRef], limit: Int = QuestionAnswerAttachments.maxAttachments) -> Int {
        var list = drafts[requestId] ?? []
        let room = max(0, limit - list.count)
        list.append(contentsOf: refs.prefix(room))
        drafts[requestId] = list
        return max(0, refs.count - room)
    }

    public func remove(_ requestId: String, hash: String) {
        drafts[requestId]?.removeAll { $0.hashBlake3 == hash }
    }

    /// Prend les pièces jointes au moment de l'envoi (le brouillon est vidé).
    public func take(_ requestId: String) -> [AssetRef] {
        defer { drafts[requestId] = nil }
        return drafts[requestId] ?? []
    }
}

/// Champ de réponse libre fourni par l'app : (id de la demande, texte, désactivé) -> vue.
public typealias QuestionAnswerFieldBuilder = @MainActor (_ requestId: String, _ text: Binding<String>, _ disabled: Bool) -> AnyView

private struct QuestionAnswerFieldKey: EnvironmentKey {
    static let defaultValue: QuestionAnswerFieldBuilder? = nil
}

public extension EnvironmentValues {
    /// [wave19] Champ « Or type a custom answer » avec pièces jointes (T3 QuestionAttachments), fourni par l'app.
    var questionAnswerField: QuestionAnswerFieldBuilder? {
        get { self[QuestionAnswerFieldKey.self] }
        set { self[QuestionAnswerFieldKey.self] = newValue }
    }
}
