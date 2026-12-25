@testable import FondationKit
import Foundation
import Testing

/// A new chat shows at once, before the host has it (#16, #26).
@MainActor
struct CreatingThreadsTests {
    private let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)

    private func first(_ text: String = "Hello") -> OutboxMessage {
        var m = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: text)
        m.create = .init(projectId: "p", title: text, provider: "claude-default")
        return m
    }

    private func shell(_ threads: [ThreadSummary] = []) -> ShellSnapshot {
        let env = EnvironmentDescriptor(environmentId: "e", name: "Mac", hostname: "mac", os: "macos", arch: "arm64", alwaysOn: false,
                                        protocolVersion: 1, daemonVersion: "1", idleRssKb: 0, routes: [], tailscaleIp: nil)
        return ShellSnapshot(environment: env, projects: [], activeThreads: threads, settledCount: 0, cursorSeq: 1)
    }

    private func item(_ id: String, _ m: OutboxMessage, ordinal: UInt64, type: String = "user_message") throws -> TurnItem {
        try JSONDecoder().decode(TurnItem.self, from: Data(#"{"id":"\#(id)","thread_id":"\#(m.threadId)","run_id":"\#(m.runId!)","ordinal":\#(ordinal),"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"\#(type)","text":"\#(m.text)"}}"#.utf8))
    }

    @Test func theChatOpensAtOnceWithItsMessage() async {
        store.shell = shell()
        let m = first()
        store.beginThread(for: m)
        #expect(store.selectedThreadId == m.threadId && store.isCreating(m.threadId))
        #expect(store.currentPage?.items.map(\.kind.text) == ["Hello"])
        #expect(store.shell?.activeThreads.map(\.id) == [m.threadId])
        // Opening it asks the host for nothing: no "not found", no error.
        await store.loadThread(m.threadId)
        #expect(store.selectedThreadId == m.threadId && store.lastError == nil && store.currentPage != nil)
    }

    @Test func aChatTheHostDoesNotKnowYetHasNoFailedChanges() async {
        let m = first()
        store.beginThread(for: m)
        await store.refreshDiff(threadId: m.threadId)
        #expect(!store.diffLoadFailed && !store.diffLoading, "no Retry for a chat that is being created")
        store.creatingAccepted(m.threadId)
        await store.refreshDiff(threadId: m.threadId)
        #expect(store.diffLoadFailed, "the host has the chat and does not answer")
    }

    /// What the panel says while the changes of `threadId` are read.
    private func loadsWhileReading(_ threadId: String) async -> Bool {
        let read = Task { await store.refreshDiff(threadId: threadId) }
        await Task.yield()
        defer { read.cancel() }
        let loads = store.diffLoading
        await read.value
        return loads
    }

    @Test func changesReadAgainDoNotSayLoading() async {
        let m = first()
        store.beginThread(for: m)
        #expect(await !loadsWhileReading(m.threadId), "a chat being created has none")
        store.creatingAccepted(m.threadId)
        let c = URLSessionConfiguration.ephemeral, real = store.session
        c.protocolClasses = [ListsStub.self]
        store.session = URLSession(configuration: c)
        #expect(await !loadsWhileReading(m.threadId), "nor when the host has it")
        #expect(await !loadsWhileReading(m.threadId), "the same changes again")
        store.diffScope = "turn"
        #expect(await loadsWhileReading(m.threadId), "other changes")
        store.session = real // no host answers
        #expect(await loadsWhileReading("another"), "another chat")
        #expect(await loadsWhileReading("another"), "the last try failed")
    }

    @Test func theLocalRowGivesWayToTheHostsOne() throws {
        store.shell = shell()
        let a = first("a"), b = first("b")
        store.beginThread(for: a, select: false)
        store.beginThread(for: b, select: false)
        // A shell read before the creation does not make the chats blink.
        #expect(Set(store.shellArrived(shell()).activeThreads.map(\.id)) == [a.threadId, b.threadId])
        let host = try #require(store.shell?.activeThreads.first { $0.id == a.threadId })
        #expect(store.shellArrived(shell([host])).activeThreads.filter { $0.id == a.threadId }.count == 1)
        #expect(!store.isCreating(a.threadId) && store.isCreating(b.threadId))
        #expect(store.shellArrived(shell()).activeThreads.map(\.id) == [b.threadId], "a chat deleted later does not come back")
    }

    @Test func theFirstMessageIsThereOnceWhateverTheHostSends() throws {
        let m = first()
        store.beginThread(for: m)
        store.creatingAccepted(m.threadId)
        let thread = try #require(store.currentPage?.thread)
        // Created, message not arrived: the local one stays.
        let empty = TimelinePage(thread: thread, items: [], hasEarlier: false, gapBeforeOrdinal: nil, totalItems: 0)
        #expect(store.settlingFirstMessage(empty).items.map(\.id) == ["local_\(m.runId!)"])
        // The stream brings it: it replaces the local one.
        let real = try item("itm_1", m, ordinal: 1)
        let page = TimelinePage(thread: thread, items: store.currentPage!.items + [real], hasEarlier: false, gapBeforeOrdinal: nil, totalItems: 2)
        #expect(store.settlingFirstMessage(page).items.map(\.id) == ["itm_1"])
    }

    @Test func aRefusedFirstMessageLeavesTheChatEmpty() {
        store.shell = shell()
        let m = first()
        store.beginThread(for: m)
        store.creatingAccepted(m.threadId)
        store.dropFirstMessage(m.threadId)
        #expect(store.currentPage?.items.isEmpty == true && store.selectedThreadId == m.threadId)
    }

    @Test func aMessageTakenBackClosesTheChat() {
        store.shell = shell()
        let m = first()
        store.beginThread(for: m)
        store.dropCreating(m.threadId)
        #expect(store.shell?.activeThreads.isEmpty == true && store.selectedThreadId == nil && store.currentPage == nil)
    }
}
