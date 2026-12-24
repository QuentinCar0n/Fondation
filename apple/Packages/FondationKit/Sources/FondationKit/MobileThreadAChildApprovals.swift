// Above the composer of a chat, on the iPhone and iPad: the request of a sub-agent that waits
// (CoordinatorChildRequests.swift, issue #12), at most 320 pt or half of the screen.
#if os(iOS)
import SwiftUI

public struct MobileThreadAChildApprovals: View {
    let store: FondationStoreViewModel
    let threadId: String

    public init(store: FondationStoreViewModel, threadId: String) {
        self.store = store
        self.threadId = threadId
    }

    public var body: some View {
        // The main chat (#28) answers for every chat, read again on events.
        if threadId == MainChat.threadId, MainChatCenter.shared.isOn { MainChatComposerStack(store: store) } else {
            ChildRequestsCard(store: store, threadId: threadId, tallest: min(320, UIScreen.main.bounds.height / 2))
                .id(threadId)
        }
    }
}
#endif
