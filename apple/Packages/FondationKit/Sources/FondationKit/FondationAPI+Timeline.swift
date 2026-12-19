import Foundation

// Actions de la timeline façon T3 : "Edit from here", "Fork from this response".

/// Choix du dialogue "Edit from here?" de T3.
public enum EditFromHereMode: Sendable, Equatable {
    /// "Revert files too" : restaure les fichiers au checkpoint qui précède le message.
    case revertFiles
    /// "Revert and keep changes" : garde les fichiers tels quels.
    case keepChanges
}

/// Demande émise par la ligne d'un message utilisateur quand on confirme "Edit from here".
public struct EditFromHereRequest: Sendable, Equatable {
    public let itemId: String
    public let threadId: String
    public let ordinal: UInt64
    /// Texte du message, à remettre dans le composer.
    public let text: String
    /// Pièces jointes du message, à remettre dans le composer.
    public let attachments: [AssetRef]
    public let mode: EditFromHereMode

    public init(
        itemId: String,
        threadId: String,
        ordinal: UInt64,
        text: String,
        attachments: [AssetRef] = [],
        mode: EditFromHereMode
    ) {
        self.itemId = itemId
        self.threadId = threadId
        self.ordinal = ordinal
        self.text = text
        self.attachments = attachments
        self.mode = mode
    }
}

/// Réponse de `POST /api/threads/{id}/edit-from-here`.
public struct EditFromHereResult: Decodable, Sendable, Equatable {
    public let checkpointId: String?
    public let text: String?
    public let attachments: [AssetRef]
    public let reverted: Bool
    /// La conversation a été tronquée à partir du message (inclus).
    public let truncated: Bool
    /// Nombre d'éléments retirés de la timeline.
    public let removedItems: UInt64

    enum CodingKeys: String, CodingKey {
        case checkpointId = "checkpoint_id", text, attachments, reverted, truncated
        case removedItems = "removed_items"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        checkpointId = try c.decodeIfPresent(String.self, forKey: .checkpointId)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        attachments = try c.decodeIfPresent([AssetRef].self, forKey: .attachments) ?? []
        reverted = try c.decodeIfPresent(Bool.self, forKey: .reverted) ?? false
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        removedItems = try c.decodeIfPresent(UInt64.self, forKey: .removedItems) ?? 0
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// "Edit from here" (T3) : la conversation revient avant ce message (le message et tout ce
    /// qui suit disparaissent de la timeline), les fichiers sont restaurés au checkpoint
    /// précédent si `mode == .revertFiles`. Le texte est à remettre dans le composer par l'appelant.
    /// Renvoie `nil` si le serveur refuse (tour en cours : 409, ordinal invalide : 422).
    @discardableResult
    func editFromHere(_ request: EditFromHereRequest) async -> EditFromHereResult? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/threads/\(request.threadId)/edit-from-here"))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "ordinal": request.ordinal,
            "revert_files": request.mode == .revertFiles
        ])
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        let result = try? JSONDecoder().decode(EditFromHereResult.self, from: data)
        // Retire tout de suite les éléments tronqués, avant le rechargement depuis le serveur.
        if result?.truncated == true, let page = currentPage, page.thread.id == request.threadId {
            let kept = page.items.filter { $0.ordinal < request.ordinal }
            currentPage = TimelinePage(
                thread: page.thread,
                items: kept,
                hasEarlier: page.hasEarlier,
                gapBeforeOrdinal: page.gapBeforeOrdinal,
                totalItems: page.totalItems - min(page.totalItems, result?.removedItems ?? 0)
            )
        }
        await loadThread(request.threadId, includeDiff: result?.reverted == true, select: false)
        return result
    }

    /// "Fork from this response" : nouveau fil contenant la conversation jusqu'à cet élément
    /// inclus. Sa première réponse repart d'une session neuve qui reçoit cette conversation.
    func forkFromItem(_ item: TurnItem) async {
        await forkThread(item.threadId, upToOrdinal: item.ordinal)
    }
}
