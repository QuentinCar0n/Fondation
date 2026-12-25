import FondationKit
import XCTest
@testable import FondationMobile

/// The files of a draft, and the message sent while they are on their way (issue #25).
@MainActor
final class UploadWaitTests: XCTestCase {
    /// No engine answers there: every test is offline.
    private let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
    private var keys: [String] = []

    override func tearDown() async throws {
        for k in keys { ComposerDraftStore.shared.save(k, .init(text: "")) }
        for n in told { NoticeCenter.shared.withdraw(notice: n.id) }
    }

    /// The notices of a message that stayed in the draft of a chat that was left.
    private var told: [AppNotice] { NoticeCenter.shared.pendingNotices.filter { keys.contains($0.threadId ?? "") } }

    /// What a message left with, and how often its composer was emptied.
    @MainActor private final class Sent {
        var files: [[String]] = []
        var emptied = 0
    }

    /// Bytes that arrive when the test says so.
    @MainActor private final class Gate {
        var open = false
        func passed() async { while !open { try? await Task.sleep(for: .milliseconds(2)) } }
    }

    /// The message is in the outbox before its draft ends: an app killed between the two keeps the words (#16).
    func testTheDraftIsStillThereWhenTheMessageLeaves() {
        let key = draft(), queue = MobileScreensUploadQueue.of(key)
        ComposerDraftStore.shared.save(key, .init(text: "words"))
        var seen: String?
        queue.send(words: "words", quote: [], needsFile: false, empty: {}) { _ in seen = ComposerDraftStore.shared.draft(key)?.text }
        XCTAssertEqual(seen, "words")
        XCTAssertNil(ComposerDraftStore.shared.draft(key))
    }

    private func draft() -> String {
        let key = "thr_test_\(UUID().uuidString)"
        keys.append(key)
        return key
    }

    private func ref(_ hash: String, _ name: String, mime: String = "image/png") throws -> AssetRef {
        try JSONDecoder().decode(AssetRef.self, from: Data(#"{"hash_blake3":"\#(hash)","filename":"\#(name)","mime":"\#(mime)","size_bytes":1}"#.utf8))
    }

    private func upload(_ name: String, in q: MobileScreensUploadQueue) -> UUID { q.add(filename: name, mime: "image/png", data: Data()) }

    private func sendMessage(_ words: String = "look", quote: [String] = ["", ""], needsFile: Bool = false, in q: MobileScreensUploadQueue) -> Sent {
        let sent = Sent()
        q.send(words: words, quote: quote, needsFile: needsFile, empty: { sent.emptied += 1 }) { sent.files.append($0.map(\.filename)) }
        return sent
    }

    private func source(_ name: String, _ gate: Gate, read file: MobileIncomingFile?) -> MobileIncomingSource {
        MobileIncomingSource(filename: name, mime: "text/plain") { await gate.passed(); return file }
    }

    private func text(_ name: String) -> MobileIncomingFile { MobileIncomingFile(filename: name, mime: "text/plain", data: Data(name.utf8)) }

    private func until(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: The message waits

    func testAMessageLeavesOnceWithTheImagesThatWereOnTheirWay() throws {
        let q = MobileScreensUploadQueue(draft: draft())
        let a = upload("a.png", in: q), b = upload("b.png", in: q)
        let sent = sendMessage(in: q)
        q.finish(b, ref: try ref("b", "b.png"))
        XCTAssertEqual(sent.files, [], "it left without the first image")
        q.finish(a, ref: try ref("a", "a.png"))
        XCTAssertEqual(sent.files, [["a.png", "b.png"]])
        XCTAssertEqual(sent.emptied, 1)
        XCTAssertEqual(q.files, [], "an image of the message is in the next draft")
        XCTAssertNil(ComposerDraftStore.shared.draft(q.draft))
    }

    func testAMessageWithNothingOnItsWayLeavesAtOnce() throws {
        let q = MobileScreensUploadQueue(draft: draft())
        q.finish(upload("a.png", in: q), ref: try ref("a", "a.png"))
        XCTAssertEqual(sendMessage(in: q).files, [["a.png"]])
    }

    func testAFailedUploadDoesNotHoldTheMessage() throws {
        let q = MobileScreensUploadQueue(draft: draft())
        let a = upload("a.png", in: q), b = upload("b.png", in: q)
        q.fail(a, "no network")
        let sent = sendMessage(in: q)
        q.finish(b, ref: try ref("b", "b.png"))
        XCTAssertEqual(sent.files, [["b.png"]])
        XCTAssertEqual(q.items.map(\.id), [a], "the failed image keeps its Retry")
    }

    /// As on the Mac: it never leaves without a file the person saw going with it.
    func testAnUploadThatFailsWhileTheMessageWaitsKeepsItInTheComposer() throws {
        let q = MobileScreensUploadQueue(draft: draft())
        let a = upload("a.png", in: q), b = upload("b.png", in: q), c = upload("c.png", in: q)
        let sent = sendMessage(in: q)
        q.finish(a, ref: try ref("a", "a.png"))
        q.fail(b, "no network")
        XCTAssertNil(q.held, "it waits for a file that will not come")
        q.finish(c, ref: try ref("c", "c.png"))
        XCTAssertEqual(sent.files, [])
        XCTAssertEqual(sent.emptied, 0)
        XCTAssertEqual(q.items.map(\.id), [b], "the failed image keeps its Retry")
        XCTAssertEqual(sendMessage(in: q).files, [["a.png", "c.png"]], "sent again, it goes without")
    }

    func testAPhotoThatCannotBeReadKeepsTheMessageInTheComposer() async {
        let q = MobileScreensUploadQueue(draft: draft()), gate = Gate(), host = store, sources = [source("Photo1", gate, read: nil)]
        let adding = Task { await q.attach(sources, store: host) }
        await until { q.busy }
        let sent = sendMessage(in: q)
        gate.open = true
        await adding.value
        XCTAssertEqual(sent.files, [])
        XCTAssertNil(q.held)
        MobileAttachmentMedia.shared.dismissNotice()
    }

    func testAMessageThatStaysIsToldWhereThePersonIs() {
        let q = MobileScreensUploadQueue(draft: draft()), composer = UUID(), media = MobileAttachmentMedia.shared
        media.dismissNotice()
        q.show(in: composer) {}
        let a = upload("a.png", in: q)
        _ = sendMessage(in: q)
        q.fail(a, "no network")
        XCTAssertNotNil(media.notice, "above the composer on screen")
        XCTAssertTrue(told.isEmpty)
        media.dismissNotice()

        MobileScreensUploadQueue.gone(composer)
        let b = upload("b.png", in: q)
        _ = sendMessage(in: q)
        q.fail(b, "no network")
        XCTAssertNil(media.notice)
        XCTAssertEqual(told.map(\.title), ["Message kept as a draft"], "over the screen the person went to")
    }

    func testAnImageAloneThatFailsIsNotAnEmptyMessage() {
        let q = MobileScreensUploadQueue(draft: draft())
        let a = upload("a.png", in: q)
        let sent = sendMessage("", needsFile: true, in: q)
        q.fail(a, "no network")
        XCTAssertEqual(sent.files, [])
        XCTAssertNil(q.held)
    }

    func testOtherWordsOrCancelTakeTheMessageBack() throws {
        let ways: [@MainActor (MobileScreensUploadQueue) -> Void] = [
            { $0.edited("look at this") }, { _ = $0.quoted(["another answer", ""]) }, { $0.release() }
        ]
        for back in ways {
            let q = MobileScreensUploadQueue(draft: draft())
            let a = upload("a.png", in: q)
            let sent = sendMessage("look", quote: ["an answer", "why?"], in: q)
            q.edited("look")
            XCTAssertFalse(q.quoted(["an answer", "why?"]))
            XCTAssertNotNil(q.held, "a chat opened again brings the same words and quote back, that is no edit")
            back(q)
            q.finish(a, ref: try ref("a", "a.png"))
            XCTAssertEqual(sent.files, [])
            XCTAssertEqual(q.files.map(\.filename), ["a.png"], "the draft keeps its image")
        }
    }

    /// Said after a moment, then long enough to be read: a short upload shows nothing.
    func testTheWaitIsShownWithoutAFlash() async throws {
        let short = MobileScreensUploadQueue(draft: draft(), showDelay: .milliseconds(30), minVisible: .milliseconds(400))
        let first = upload("a.png", in: short)
        XCTAssertEqual(sendMessage(in: short).files, [])
        short.finish(first, ref: try ref("a", "a.png"))
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertFalse(short.showsWait)

        let long = MobileScreensUploadQueue(draft: draft(), showDelay: .milliseconds(30), minVisible: .milliseconds(400))
        let second = upload("b.png", in: long)
        let sent = sendMessage(in: long)
        await until { long.showsWait }
        XCTAssertTrue(long.showsWait)
        long.finish(second, ref: try ref("b", "b.png"))
        XCTAssertTrue(long.showsWait)
        XCTAssertEqual(sent.files, [])
        await until { !long.showsWait }
        XCTAssertEqual(sent.files, [["b.png"]])
    }

    // MARK: The chat is left

    func testAnUploadThatEndsAfterTheChatWasLeftIsInItsDraft() throws {
        let key = draft(), a = upload("a.png", in: .of(key)), file = try ref("a", "a.png")
        XCTAssertEqual(MobileScreensUploadQueue.of(key).items.map(\.id), [a], "opened again, the chat shows its upload")
        MobileScreensUploadQueue.of(key).finish(a, ref: file)
        XCTAssertEqual(MobileScreensUploadQueue.of(key).files, [file])
        XCTAssertEqual(ComposerDraftStore.shared.draft(key)?.attachments, [file])
    }

    func testTheComposerThatCameBackIsTheOneEmptied() throws {
        let q = MobileScreensUploadQueue(draft: draft()), a = upload("a.png", in: q)
        let gone = sendMessage(in: q), back = Sent()
        q.show(in: UUID()) { back.emptied += 1 }
        q.finish(a, ref: try ref("a", "a.png"))
        XCTAssertEqual(gone.files, [["a.png"]])
        XCTAssertEqual([gone.emptied, back.emptied], [0, 1])
    }

    /// Its chat was closed, so no composer let its quote go: the chat brings it back once, then it can be quoted again.
    func testTheQuoteOfAMessageThatLeftDoesNotStay() throws {
        let q = MobileScreensUploadQueue(draft: draft()), a = upload("a.png", in: q)
        _ = sendMessage(quote: ["an answer", ""], in: q)
        q.finish(a, ref: try ref("a", "a.png"))
        XCTAssertTrue(q.quoted(["an answer", ""]))
        XCTAssertFalse(q.quoted(["", ""]))
        XCTAssertFalse(q.quoted(["an answer", ""]))
    }

    /// A message can leave without the queue: a dictation that ends in a chat that was left takes its files.
    func testTheFilesOfAMessageThatLeftAnotherWayDoNotComeBack() throws {
        let q = MobileScreensUploadQueue(draft: draft()), b = upload("b.png", in: q)
        q.keep([try ref("a", "a.png")])
        ComposerDraftStore.shared.save(q.draft, .init(text: ""))
        q.finish(b, ref: try ref("b", "b.png"))
        XCTAssertEqual(ComposerDraftStore.shared.draft(q.draft)?.attachments.map(\.filename), ["b.png"])
        ComposerDraftStore.shared.save(q.draft, .init(text: ""))
        q.show(in: UUID()) {}
        XCTAssertEqual(q.files, [])
    }

    /// A composer rebuilt in place shows before the old one goes.
    func testTheComposerOnScreenIsTheLastOneThatCame() {
        let q = MobileScreensUploadQueue(draft: draft()), old = UUID(), new = UUID()
        q.show(in: old) {}
        q.show(in: new) {}
        MobileScreensUploadQueue.gone(old)
        XCTAssertEqual(MobileScreensUploadQueue.shown?.draft, q.draft)
        MobileScreensUploadQueue.gone(new)
        XCTAssertNil(MobileScreensUploadQueue.shown, "a late first message would open its chat over another screen")
    }

    /// The first message is taken back before its chat exists: the one that waited in that chat has nowhere to go.
    func testAMessageThatWaitedInAChatTakenBackComesBackToo() throws {
        let project = "prj_test_back", key = MobileVoiceKey.draft(project)
        var m = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: "First")
        m.create = .init(projectId: project, title: "First", provider: "claude-default")
        keys += [key, m.threadId]
        defer { MobilePendingTasks.shared.saveDraft(projectId: project, text: "") }
        MobileMessageSend.send(m, store: store, from: key, inPlace: true)
        let chat = MobileScreensUploadQueue.of(m.threadId), home = MobileScreensUploadQueue.of(key), a = upload("a.png", in: chat)
        let sent = sendMessage("Second", in: chat)
        XCTAssertTrue(MobileMessageSend.closeUncreated(m, store: store, edit: true))
        XCTAssertEqual(MobilePendingTasks.shared.draftText(projectId: project), "First\n\nSecond")
        home.finish(a, ref: try ref("a", "a.png"))
        XCTAssertEqual(home.files.map(\.filename), ["a.png"])
        XCTAssertEqual(sent.files, [], "it left for a chat that is gone")
    }

    /// "Delete" on that first message, with no word after it: an image on its way there goes to the new chat.
    func testAnImageOnItsWayInAChatTakenBackIsNotLost() {
        let project = "prj_test_delete", key = MobileVoiceKey.draft(project)
        var m = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: "First")
        m.create = .init(projectId: project, title: "First", provider: "claude-default")
        keys += [key, m.threadId]
        MobileMessageSend.send(m, store: store, from: key, inPlace: true)
        let a = upload("a.png", in: .of(m.threadId))
        XCTAssertTrue(MobileMessageSend.closeUncreated(m, store: store, edit: false))
        XCTAssertEqual(MobileScreensUploadQueue.of(key).items.map(\.id), [a])
    }

    func testAFirstMessageThatWaitedDoesNotTakeTheScreen() {
        let project = "prj_test_wait", key = MobileVoiceKey.draft(project)
        var m = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: "Late words")
        m.create = .init(projectId: project, title: "Late words", provider: "claude-default")
        m.environment = "env_of_the_tap"
        MobileMessageSend.send(m, store: store, from: key, inPlace: true, select: false)
        defer { MessageOutbox.shared.take(m.id) }
        XCTAssertNil(store.selectedThreadId)
        XCTAssertTrue(store.isCreating(m.threadId))
        XCTAssertEqual(MessageOutbox.shared.messages(for: m.threadId).first?.environment, "env_of_the_tap")
    }

    // MARK: Another draft

    func testTheFilesOfANewChatFollowItsProject() async throws {
        let old = MobileScreensUploadQueue.of(draft()), new = MobileScreensUploadQueue.of(draft())
        old.keep([try ref("a", "a.png")])
        let gate = Gate(), host = store, sources = [source("b", gate, read: text("b.txt"))]
        let reading = Task { await old.attach(sources, store: host) }
        await until { old.items.count == 1 }
        XCTAssertNil(old.move(to: new))
        XCTAssertEqual([old.files.count, old.items.count], [0, 0])
        XCTAssertNil(ComposerDraftStore.shared.draft(old.draft))
        XCTAssertEqual(new.files.map(\.filename), ["a.png"])
        gate.open = true
        await reading.value
        XCTAssertEqual(new.items.map(\.filename), ["b.txt"], "read after the change, it goes on in the new project")
        XCTAssertEqual(new.items.map(\.reading), [false])
    }

    func testAMessageThatWaitedInTheOtherDraftGivesItsWordsBack() throws {
        let old = MobileScreensUploadQueue(draft: draft()), new = MobileScreensUploadQueue(draft: draft())
        let a = upload("a.png", in: new), sent = sendMessage("words of the other project", in: new)
        XCTAssertEqual(old.move(to: new), "words of the other project")
        new.finish(a, ref: try ref("a", "a.png"))
        XCTAssertEqual(sent.files, [])
    }

    func testAFileThatFailedFollowsTheFirstMessageIntoItsChat() {
        let home = MobileScreensUploadQueue(draft: draft()), chat = MobileScreensUploadQueue(draft: draft())
        let a = upload("a.png", in: home)
        home.fail(a, "no network")
        home.move(to: chat)
        XCTAssertTrue(home.items.isEmpty)
        XCTAssertEqual(chat.items.map(\.id), [a])
        XCTAssertEqual(chat.items.first?.failed, "no network")
    }

    // MARK: Chips

    func testOnePlacePerChosenFileAtOnce() async throws {
        let q = MobileScreensUploadQueue(draft: draft()), gates = [Gate(), Gate(), Gate()], host = store
        let sources = [source("Photo1", gates[0], read: text("one.txt")), source("Photo2", gates[1], read: nil),
                       source("Photo3", gates[2], read: text("three.txt"))]
        let adding = Task { await q.attach(sources, store: host) }
        await until { !q.items.isEmpty }
        XCTAssertEqual(q.items.map(\.filename), ["Photo1", "Photo2", "Photo3"])
        XCTAssertEqual(q.items.map(\.reading), [true, true, true])
        XCTAssertTrue(q.busy, "a message waits for a file being read too")
        let places = MobileAttachmentChipRow.chips(q).map(\.id)

        gates[0].open = true
        await until { q.items.first?.reading == false }
        XCTAssertEqual(q.items.map(\.filename), ["one.txt", "Photo2", "Photo3"])
        XCTAssertEqual(MobileAttachmentChipRow.chips(q).map(\.id), places)

        gates[1].open = true
        await until { q.items.count == 2 }
        gates[2].open = true
        await adding.value
        XCTAssertEqual(q.items.map(\.filename), ["one.txt", "three.txt"], "a file that cannot be read gives its place back")
        XCTAssertEqual(MobileAttachmentChipRow.chips(q).map(\.id), [places[0], places[2]])
        MobileAttachmentMedia.shared.dismissNotice()
    }

    func testAPhotoRemovedWhileItIsReadLeavesNoWarningForTheNextOne() async {
        let q = MobileScreensUploadQueue(draft: draft()), gate = Gate(), host = store, sources = [source("Photo1", gate, read: nil)]
        let adding = Task { await q.attach(sources, store: host) }
        await until { q.busy }
        q.remove(q.items[0].id)
        gate.open = true
        await adding.value
        XCTAssertTrue(MobileAttachmentIntake.readWarnings.isEmpty)
    }

    func testAnUploadThatEndedBehindAnEarlierOneIsAFileAlready() throws {
        let q = MobileScreensUploadQueue(draft: draft())
        let a = upload("a.png", in: q), b = upload("b.png", in: q), file = try ref("b", "b.png")
        let before = MobileAttachmentChipRow.chips(q).map(\.id)
        q.finish(b, ref: file)
        XCTAssertEqual(MobileAttachmentChipRow.chips(q).map(\.asset), [nil, file], "its thumbnail and its preview come from the file")
        q.finish(a, ref: try ref("a", "a.png"))
        XCTAssertEqual(MobileAttachmentChipRow.chips(q).map(\.id), before, "a chip that blinks")
    }

    func testTheSameImageTwiceIsOneChip() throws {
        let q = MobileScreensUploadQueue(draft: draft())
        let a = upload("a.png", in: q), copy = upload("copy.png", in: q)
        q.finish(copy, ref: try ref("same", "copy.png"))
        q.finish(a, ref: try ref("same", "a.png"))
        XCTAssertEqual(MobileAttachmentChipRow.chips(q).count, 1)
        q.finish(upload("a.png", in: q), ref: try ref("same", "a.png"))
        XCTAssertEqual(MobileAttachmentChipRow.chips(q).count, 1)
    }

    func testTwoDocumentsOfTheSameContentAreTwoChips() throws {
        let q = MobileScreensUploadQueue(draft: draft())
        let a = try ref("same", "a.txt", mime: "text/plain"), b = try ref("same", "b.txt", mime: "text/plain")
        q.finish(upload("a.txt", in: q), ref: a)
        q.finish(upload("b.txt", in: q), ref: b)
        XCTAssertEqual(Set(MobileAttachmentChipRow.chips(q).map(\.id)).count, 2)
        q.remove(a)
        XCTAssertEqual(q.files, [b], "removing one chip removed both")
    }
}
