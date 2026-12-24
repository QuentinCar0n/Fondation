import SwiftUI

/// The pages a finished chat made, drawn by the artifact cards (#30). The entry carries their
/// identity only: the page comes from the daemon, and the card's place is there before it.
struct MainChatArtifacts: View {
    let refs: [ChatRefDTO]
    let threadId: String
    @Environment(\.timelineStore) private var store
    @State private var pages: [String: ArtifactVersionDTO] = [:]

    var body: some View {
        if !refs.isEmpty {
            ArtifactCardGroup(items: refs.compactMap { $0.item(threadId: threadId, page: pages[$0.itemId]) })
                .task(id: refs) {
                    guard let store else { return }
                    for ref in refs {
                        guard let card = ref.artifact, card.hasPage, pages[ref.itemId]?.version != card.version else { continue }
                        pages[ref.itemId] = await store.artifactVersion(card.id, card.version)
                    }
                }
        }
    }
}

extension ChatRefDTO {
    /// The artifact as an item of its own chat, with its page once it is here.
    func item(threadId: String, page: ArtifactVersionDTO?) -> TurnItem? {
        guard let artifact, let card = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(artifact)) else { return nil }
        let kind: [String: Any] = ["type": "html_visual", "title": title ?? page?.title ?? "", "html": page?.html ?? "", "artifact": card]
        let item: [String: Any] = ["id": itemId, "thread_id": threadId, "run_id": "", "ordinal": 0,
                                   "created_at_ms": 0, "updated_at_ms": page?.createdAtMs ?? 0, "kind": kind]
        guard let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
        return try? JSONDecoder().decode(TurnItem.self, from: data)
    }
}
