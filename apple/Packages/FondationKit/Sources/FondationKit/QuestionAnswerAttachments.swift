import Foundation
import Observation
import SwiftUI

// [wave19] QuestionAttachments.tsx : fichiers joints à la réponse libre d'une question (bouton
// « Add attachment », bande des pièces jointes, collage d'images). Les brouillons sont gardés par demande
// et partent avec la réponse (`respond_user_input.attachments`,
// une liste par question). L'app iOS fournit le champ (collage natif, sélecteurs) par l'environnement ;
// sans lui la carte garde son champ texte simple.

@MainActor @Observable
public final class QuestionAnswerAttachments {
    public static let shared = QuestionAnswerAttachments()

    /// PROVIDER_SEND_TURN_MAX_ATTACHMENTS.
    nonisolated public static let maxAttachments = 100

    /// Brouillons par demande.
    public private(set) var drafts: [String: [AssetRef]] = [:]
    private var uploads: [String: Int] = [:]

    public init() {}

    /// A picker or paste may still be reading data before the first file is uploaded.
    public func beginUpload(_ requestId: String) { uploads[requestId, default: 0] += 1 }
    public func endUpload(_ requestId: String) {
        guard let count = uploads[requestId] else { return }
        uploads[requestId] = count > 1 ? count - 1 : nil
    }
    public func isUploading(_ requestId: String) -> Bool { uploads[requestId] != nil }

    public func attachments(_ requestId: String) -> [AssetRef] { drafts[requestId] ?? [] }

    /// Ajoute ce qui tient sous la limite ; renvoie le nombre refusé.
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

/// Free answer field given by the app: (request id, placeholder, text, disabled) -> view.
public typealias QuestionAnswerFieldBuilder = @MainActor (_ requestId: String, _ placeholder: String, _ text: Binding<String>, _ disabled: Bool) -> AnyView

private struct QuestionAnswerFieldKey: EnvironmentKey {
    static let defaultValue: QuestionAnswerFieldBuilder? = nil
}

public extension EnvironmentValues {
    /// [wave19] Free answer field with attachments, given by the app.
    var questionAnswerField: QuestionAnswerFieldBuilder? {
        get { self[QuestionAnswerFieldKey.self] }
        set { self[QuestionAnswerFieldKey.self] = newValue }
    }
}
