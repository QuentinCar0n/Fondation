@testable import FondationKit
import FondationSpeech
import Foundation
import Testing

/// Text a person sends is never lost and runs once (#16): outbox written before the network, killed at each
/// step, offline, refused, two devices.
@MainActor
struct MessageOutboxTests {
    /// The daemon as the outbox sees it: it runs each key once, whatever the number of tries.
    final class Host: OutboxHost {
        var isConnected = true
        var outboxEnvironment: String? = "mac-1"
        var working: Set<String> = []
        /// Chats with a turn on the daemon, whatever the lists of the device say (`working`): a second turn is refused.
        var busy: Set<String>?
        /// Statuses of the next answers. 0 with `lost`: the daemon took it, its answer did not come back.
        var answers: [Int] = []
        var lost = false
        var created: [String] = []
        var ran: [(thread: String, text: String, way: MessageRoute?)] = []
        var tries = 0
        var hang = false
        /// Just before an answer goes back.
        var onAnswer: (() -> Void)?
        private var keys: Set<String> = []

        func outboxRoute(_ m: OutboxMessage) -> MessageRoute { working.contains(m.threadId) ? .followUp(m.followUp ?? "auto") : .turn }

        func outboxCreate(_ m: OutboxMessage) async -> OutboxReply {
            await answer(m.create!.key) { self.created.append(m.threadId) }
        }

        func outboxSend(_ m: OutboxMessage) async -> OutboxReply {
            if let b = busy, m.route == .turn {
                if b.contains(m.threadId) { tries += 1; return OutboxReply(status: 400, failure: "thread is busy (state=running)", busy: true) }
                busy?.insert(m.threadId)
            }
            // A follow-up and a turn do not share their key on the daemon.
            return await answer("\(m.route.map { "\($0)" } ?? "")\(m.idempotencyKey ?? "")") { self.ran.append((m.threadId, m.text, m.route)) }
        }

        private func answer(_ key: String, _ take: () -> Void) async -> OutboxReply {
            tries += 1
            let status = answers.isEmpty ? 200 : answers.removeFirst()
            if (200..<300).contains(status) || (status == 0 && lost), keys.insert(key).inserted { take() }
            while hang { try? await Task.sleep(for: .milliseconds(5)) }
            onAnswer?()
            return OutboxReply(status: status, failure: status == 200 ? nil : "No \(status)")
        }
    }

    private let defaults: UserDefaults
    private let disk: DeviceStore
    private let host = Host()

    init() {
        defaults = UserDefaults(suiteName: "outbox-\(UUID().uuidString)")!
        disk = DeviceStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString)"), earlier: defaults)
    }

    private func open() -> MessageOutbox { MessageOutbox(storeKey: "t", disk: disk) }

    private func first(_ text: String = "first") -> OutboxMessage {
        var m = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: text)
        m.create = .init(projectId: "p", title: text, provider: "claude-default")
        return m
    }

    @Test func aMessageLeavesTheOutboxOnceTheHostTookIt() async {
        let box = open()
        box.add(OutboxMessage(threadId: "A", text: "one"))
        box.add(OutboxMessage(threadId: "A", text: "two"))
        #expect(box.messages.map(\.sendState) == [.sending, .sending])
        await box.run("A", host: host)
        #expect(host.ran.map(\.text) == ["one", "two"])
        #expect(box.messages.isEmpty && open().messages.isEmpty)
    }

    /// Two messages wait in a chat that is not open: the first one starts a turn, and the lists of the device
    /// still say that nothing runs there.
    @Test func theSecondWaitingMessageGoesBehindTheFirst() async {
        host.busy = []
        let box = open()
        box.enqueue(threadId: "A", text: "one", provider: nil, model: nil)
        box.enqueue(threadId: "A", text: "two", provider: nil, model: nil)
        await box.flush(host: host)
        #expect(host.ran.map(\.text) == ["one", "two"])
        #expect(host.ran.map(\.way) == [.turn, .followUp("auto")])
        #expect(host.tries == 2 && box.messages.isEmpty && box.rejected.isEmpty)
    }

    /// The chat got a turn from another device, or stopped on a question, while the message waited.
    @Test func aWaitingMessageGoesBehindATurnTheListsDoNotShow() async {
        host.busy = ["A"]
        let box = open()
        box.enqueue(threadId: "A", text: "one", provider: nil, model: nil)
        await box.flush(host: host)
        #expect(host.ran.map(\.way) == [.followUp("auto")])
        #expect(box.messages.isEmpty && box.rejected.isEmpty)
    }

    /// Another provider: the daemon holds the turn with its provider, a follow-up would refuse it.
    @Test func aSecondMessageForAnotherProviderStaysATurn() async {
        let box = open()
        box.enqueue(threadId: "A", text: "one", provider: "claude", model: nil)
        box.enqueue(threadId: "A", text: "two", provider: "codex", model: nil)
        await box.flush(host: host)
        #expect(host.ran.map(\.way) == [.turn, .turn])
    }

    @Test func killedBeforeTheSendItLeavesAtTheNextLaunch() async {
        let m = first()
        open().add(m)
        // The app dies here: nothing was called.
        let box = open()
        #expect(box.messages.map(\.runId) == [m.runId] && box.messages[0].sendState == .queued)
        await box.flush(host: host)
        #expect(host.created == [m.threadId] && host.ran.map(\.text) == ["first"])
        #expect(box.messages.isEmpty)
    }

    @Test func killedAfterTheSendItRunsOnce() async {
        let m = first()
        let before = open()
        before.add(m)
        host.answers = [200, 0]; host.lost = true
        host.hang = true
        let run = Task { await before.run(m.threadId, host: host) }
        while host.tries < 1 { await Task.yield() }
        host.hang = false
        await run.value
        #expect(host.ran.count == 1)
        // Next launch: the message is still there, created chat, same ids.
        let box = open()
        #expect(box.messages.first?.waitsForChat == false)
        await box.flush(host: host)
        #expect(host.created.count == 1 && host.ran.count == 1)
        #expect(box.messages.isEmpty)
    }

    /// The first try went out as a turn and its answer was lost: the chat works because of it. The retry
    /// must not become a follow-up of itself.
    @Test func aRetryKeepsTheWayOfTheFirstTry() async {
        let box = open()
        box.add(OutboxMessage(threadId: "A", text: "hello"))
        host.answers = [0]; host.lost = true
        await box.run("A", host: host)
        #expect(box.messages.first?.sendState == .queued)
        host.working = ["A"]
        await open().flush(host: host)
        #expect(host.ran.count == 1)
    }

    @Test func offlineThenOnline() async {
        host.isConnected = false
        let box = open()
        box.add(first("a"), connected: false)
        box.enqueue(threadId: "B", text: "b", provider: nil, model: nil, runtimeMode: "auto")
        await box.flush(host: host)
        #expect(host.tries == 0 && box.messages.map(\.sendState) == [.queued, .queued])
        host.isConnected = true
        await box.keepFlushing(host: host)
        #expect(Set(host.ran.map(\.text)) == ["a", "b"])
        #expect(box.messages.isEmpty)
    }

    /// Cut while the message was about to leave: it waits, it does not say "Sending…" for ever.
    @Test func cutDuringASendItWaits() async {
        let box = open()
        box.add(OutboxMessage(threadId: "A", text: "x"))
        host.isConnected = false
        await box.run("A", host: host)
        #expect(box.messages.map(\.sendState) == [.queued] && box.sendingSince.isEmpty)
    }

    @Test func aRefusedMessageGivesItsTextAndFilesBackAndTheNextOneLeaves() async {
        let box = open()
        let file = AssetRef(hashBlake3: "h", filename: "a.png", mime: "image/png", sizeBytes: 1)
        box.add(OutboxMessage(threadId: "A", text: "no", attachments: [file]))
        box.add(OutboxMessage(threadId: "A", text: "yes"))
        host.answers = [400]
        await box.run("A", host: host)
        #expect(host.ran.map(\.text) == ["yes"])
        // Kept across a kill, given once.
        let next = open()
        let back = next.takeRejected("A")
        #expect(back?.text == "no" && back?.reason == "No 400" && back?.attachments == [file])
        #expect(next.takeRejected("A") == nil && open().rejected.isEmpty)
    }

    @Test func twoRefusalsKeepBothTexts() {
        let box = open()
        box.reject("A", RejectedMessage(text: "one", reason: "r"))
        box.reject("A", RejectedMessage(text: "two", reason: "r"))
        #expect(box.rejected["A"]?.text == "one\n\ntwo")
    }

    @Test func aRefusedChatKeepsItsMessageWithARetry() async {
        let box = open()
        let m = first()
        box.add(m)
        box.add(OutboxMessage(threadId: m.threadId, text: "second"))
        host.answers = [400]
        await box.run(m.threadId, host: host)
        #expect(box.messages.map(\.sendState) == [.failed, .queued] && box.messages[0].failure == "No 400")
        await box.flush(host: host)
        #expect(host.tries == 1, "nothing goes to a chat that does not exist")
        await box.retry(m.id, host: host)
        #expect(host.created == [m.threadId] && host.ran.map(\.text) == ["first", "second"])
    }

    @Test func aHostErrorOnAFreshSendAsksForARetry() async {
        let box = open()
        box.add(OutboxMessage(threadId: "A", text: "x"))
        host.answers = [500]
        await box.run("A", host: host)
        #expect(box.messages.map(\.sendState) == [.failed])
        host.answers = [500]
        await box.retry(box.messages[0].id, host: host)
        #expect(box.messages.map(\.sendState) == [.failed])
    }

    /// "Will send when connected" is false once the host answers: after a few errors the message says why.
    @Test func aWaitingMessageTheHostKeepsFailingSaysSo() async {
        let box = open()
        box.enqueue(threadId: "B", text: "y", provider: nil, model: nil, runtimeMode: "auto")
        host.answers = [500, 429, 500]
        await box.flush(host: host)
        await box.flush(host: host)
        #expect(box.messages.map(\.sendState) == [.queued])
        await box.flush(host: host)
        #expect(box.messages.map(\.sendState) == [.failed])
        #expect(box.messages.first?.failure == "No 500")
        await box.retry(box.messages[0].id, host: host)
        #expect(box.messages.isEmpty && host.ran.count == 1)
    }

    /// The Mac shows the lines of the outbox, and the lists a mark, while a chat holds text that did not leave.
    @Test func aChatHoldsUnsentTextUntilItLeavesOrIsTakenBack() async {
        let box = open()
        box.add(OutboxMessage(threadId: "A", text: "x"))
        #expect(!box.holdsUnsent("A"), "on its way")
        host.answers = [500]
        await box.run("A", host: host)
        #expect(box.holdsUnsent("A") && !box.holdsUnsent("B"))
        await box.retry(box.messages[0].id, host: host)
        #expect(!box.holdsUnsent("A"))
        box.add(OutboxMessage(threadId: "A", text: "y"))
        host.answers = [409]
        await box.run("A", host: host)
        #expect(box.holdsUnsent("A"))
        _ = box.takeRejected("A")
        #expect(!box.holdsUnsent("A"))
    }

    /// The host restarts (503): a message just sent waits and leaves by itself.
    @Test func aMessageSentDuringARestartOfTheHostWaits() async {
        let box = open()
        box.add(OutboxMessage(threadId: "A", text: "x"))
        host.answers = [503]
        await box.run("A", host: host)
        #expect(box.messages.map(\.sendState) == [.queued])
        await box.flush(host: host)
        #expect(box.messages.isEmpty && host.ran.count == 1)
    }

    /// Sent during a running turn, files included: the follow-up choice travels with the message (#11).
    @Test func aMessageWithFilesFollowsTheFollowUpChoice() async {
        host.working = ["A"]
        let box = open()
        var m = OutboxMessage(threadId: "A", text: "look", attachments: [AssetRef(hashBlake3: "h", filename: "a", mime: "m", sizeBytes: 1)])
        m.followUp = "steer"
        box.add(m)
        await box.run("A", host: host)
        #expect(host.ran.first?.way == .followUp("steer"))
    }

    @Test func twoDevicesEachDeliverOnce() async {
        let phone = open(), mac = MessageOutbox(storeKey: "mac", disk: disk)
        phone.add(OutboxMessage(threadId: "A", text: "same words"))
        mac.add(OutboxMessage(threadId: "A", text: "same words"))
        host.answers = [0, 200]; host.lost = true
        async let a: Void = phone.run("A", host: host)
        async let b: Void = mac.run("A", host: host)
        _ = await (a, b)
        await phone.flush(host: host)
        await mac.flush(host: host)
        // Two people's sends are two messages, even with the same words; no try made a third.
        #expect(host.ran.count == 2)
        #expect(phone.messages.isEmpty && mac.messages.isEmpty)
    }

    @Test func aMessageNeverGoesToAnotherMac() async {
        let box = open()
        var m = OutboxMessage(threadId: "A", text: "x")
        m.environment = "mac-2"
        box.add(m, connected: false)
        await box.flush(host: host)
        #expect(host.tries == 0 && box.messages.count == 1)
    }

    @Test func aMessageTakenBackIsNotSent() async {
        let box = open()
        box.enqueue(threadId: "A", text: "x", provider: nil, model: nil, runtimeMode: "auto")
        #expect(box.take(box.messages[0].id)?.text == "x")
        await box.flush(host: host)
        #expect(host.tries == 0 && open().messages.isEmpty)
    }

    /// Entries written by the version before (no route, no creation) still leave.
    @Test func anEntryOfTheVersionBeforeStillLeaves() async throws {
        let old = #"[{"id":"msg_1","threadId":"A","text":"old","createdAtMs":1,"runtimeMode":"auto","runId":"run_1","idempotencyKey":"k_1","state":"queued"}]"#
        defaults.set(Data(old.utf8), forKey: "t")
        let box = open()
        #expect(box.messages.count == 1)
        await box.flush(host: host)
        #expect(host.ran.map(\.text) == ["old"])
    }

    /// The dictation of a message is erased when the message is delivered, not before.
    @Test func theDictationOfAMessageIsKeptUntilItIsDelivered() async {
        let takes = DictationDraftTakes(journal: DictationJournal(root: FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString)")), defaults: defaults)
        let take = UUID()
        takes.hold(take, in: "A")
        let box = MessageOutbox(storeKey: "t", disk: disk, takes: takes)
        let m = OutboxMessage(threadId: "A", text: "spoken")
        box.add(m, from: "A")
        #expect(takes.held["A"] == nil)
        host.answers = [400]
        await box.run("A", host: host)
        #expect(takes.held[DictationDraftTakes.message(m.runId!)] == [take], "refused: the audio stays")
        _ = box.takeRejected("A", into: "A")
        #expect(takes.held["A"] == [take])
        box.add(OutboxMessage(threadId: "A", text: "spoken"), from: "A")
        await box.run("A", host: host)
        #expect(takes.held.isEmpty)
    }
}
