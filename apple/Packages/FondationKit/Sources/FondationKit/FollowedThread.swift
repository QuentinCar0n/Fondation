import SwiftUI

// A chat shown next to the open one: a sub-agent in the panel of the Mac or in the inspector of the
// iPad (#7, #12). The stream only carries the open chat and the side chat, so this page is read again
// while its agent works, and once more when its state changes.

@Observable @MainActor public final class FollowedThread {
    public private(set) var page: TimelinePage?
    /// The first read failed: nothing to show yet.
    public private(set) var failed = false
    /// Time between two reads while the agent works.
    static let interval: Duration = .seconds(2)

    public init() {}

    /// When the page must be read again from the start: another chat, or a new state of this one.
    public struct Key: Equatable, Sendable {
        let threadId: String
        let run: String
        let waits: Int

        public init(threadId: String, summary: ThreadSummary?) {
            self.threadId = threadId
            run = "\(summary?.runState.kind ?? "") \(summary?.runState.runId ?? "")"
            waits = Int(summary?.pendingApprovals ?? 0)
        }
    }

    /// Reads the page, then again while the agent works. The page on screen stays until the new one is
    /// there, also when the same chat is opened a second time.
    public func follow(_ threadId: String, store: FondationStoreViewModel) async {
        await follow(threadId, every: Self.interval) { await store.threadPage(threadId) }
    }

    func follow(_ threadId: String, every interval: Duration, read: () async -> TimelinePage?) async {
        if page?.thread.id != threadId { page = nil }
        failed = false
        while !Task.isCancelled {
            let next = await read()
            guard !Task.isCancelled else { return }
            if let next { if next != page { page = next } } else if page == nil { failed = true }
            guard next == nil ? page != nil : next?.thread.runState.isWorking == true else { return }
            guard (try? await Task.sleep(for: interval)) != nil else { return }
        }
    }
}

extension FondationStoreViewModel {
    /// One read of a chat that is not the open one. Nil when the daemon does not answer.
    func threadPage(_ threadId: String) async -> TimelinePage? {
        guard let (data, response) = try? await daemonData(from: baseURL.appendingPathComponent("api/threads/\(threadId)")),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(TimelinePage.self, from: data)
    }

    /// The actions of the rows of a chat shown next to the open one: they answer that chat.
    public func rowCallbacks(threadId: String?) -> TurnItemCallbacks {
        var callbacks = TurnItemCallbacks(
            onApprove: { reqId, mode, fb in Haptics.play(.approval(mode: mode)); Task { await self.respondApproval(threadId: threadId, requestId: reqId, mode: mode, feedback: fb) } },
            onAnswerQuestion: { reqId, ans in Task { await self.respondUserInput(threadId: threadId, requestId: reqId, answer: ans) } },
            onSubmitSecret: { reqId, secret, keychain in Task { await self.respondSecret(threadId: threadId, requestId: reqId, secretValue: secret, saveToKeychain: keychain) } },
            onApprovePlan: { itemId, approved, fb in Task { await self.approvePlan(threadId: threadId, itemId: itemId, approved: approved, feedback: fb) } },
            onFetchCommandOutput: { cid in Task { await self.fetchCommandOutput(commandId: cid) } },
            onRequestAction: { act in Task { await self.respond(to: act, threadId: threadId) } }
        )
        callbacks.childThread = { id in self.shell?.activeThreads.first { $0.id == id } }
        return callbacks
    }
}

/// The steps of a chat shown next to the open one stand flat in its list: the live line under them has
/// nothing to open or close, so it shows no chevron.
extension EnvironmentValues {
    @Entry var timelineStepsAreFlat = false
}

public extension View {
    /// What the rows of a flat list of steps read: the running turn of this page and its context.
    func flatTimeline(_ page: TimelinePage?, store: FondationStoreViewModel) -> some View {
        environment(\.timelineWorkingRunId, TimelineDebug.workingRunId(page))
            .environment(\.timelineContext, TimelineContext(page: page))
            .environment(\.timelineCommandOutputCut, { [store] cid in store.commandOutputIsCut(cid) })
            .environment(\.timelineAssetLoader, { [store] in await store.downloadAssetForPreview($0) })
            .environment(\.mediaHost, store.baseURL)
            .environment(\.timelineStepsAreFlat, true)
    }
}

/// The live line under the steps of a followed chat. An answer that is being written says itself that
/// the agent works.
public struct FollowedLiveRow: View {
    @Environment(\.colorScheme) private var scheme
    let page: TimelinePage
    let store: FondationStoreViewModel

    public init(page: TimelinePage, store: FondationStoreViewModel) {
        self.page = page
        self.store = store
    }

    static func shows(_ page: TimelinePage) -> Bool {
        guard page.thread.runState.isWorking else { return false }
        return !(page.items.last?.kind.type == "assistant_message" && page.items.last?.kind.streaming == true)
    }

    public var body: some View {
        if Self.shows(page) {
            ThreadWorkingIndicator(store: store, page: page,
                                   palette: .init(fg: FStyle.fg(scheme), muted: FStyle.fgMuted(scheme), tertiary: FStyle.textDim(scheme)))
        }
    }
}

/// One row of a followed chat, with its output and its actions.
public struct FollowedThreadItem: View {
    let item: TurnItem
    let store: FondationStoreViewModel

    public init(item: TurnItem, store: FondationStoreViewModel) {
        self.item = item
        self.store = store
    }

    public var body: some View {
        TurnItemRow(item: item, liveCommandOutput: item.kind.commandId.flatMap { store.commandOutputs[$0] },
                    callbacks: store.rowCallbacks(threadId: item.threadId))
    }
}
