import FondationKit
import XCTest
@testable import FondationMobile

/// The words of a take and the draft they go to (#18): none lost, none written twice, none kept while it can change.
/// `a` and `b` are two composers of the same draft, one after the other or one under the other.
@MainActor
final class DictationDraftFieldTests: XCTestCase {
    /// No engine answers there: every test is offline.
    private let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
    private let voice = MSGlobalVoice()
    private let a = UUID(), b = UUID()
    private let key = MobileVoiceKey.draft("prj_test_field_\(UUID().uuidString)")
    private let chat = "thr_test_field_\(UUID().uuidString)"
    /// Notices of other tests: the centre is shared.
    private var before: Set<String> = []

    override func setUp() async throws { before = Set(NoticeCenter.shared.pendingNotices.map(\.id)) }
    override func tearDown() async throws {
        for k in [key, chat] {
            MobileKeptDraft.save(k, text: "", files: [])
            DictationDraftTakes.shared.confirm(k)
        }
        for m in MessageOutbox.shared.messages(for: chat) { MessageOutbox.shared.take(m.id) }
        for n in told { NoticeCenter.shared.withdraw(notice: n.id) }
        MSDictationLive.shared.dismissIssues() // `deliver` offers them
    }

    /// The composer `a` shows its draft `text`, and a take starts there.
    private func start(_ text: String) {
        MobileKeptDraft.save(key, text: text)
        XCTAssertEqual(show(a, text), text)
        XCTAssertTrue(voice.claim(key, label: "New chat", phase: .idle))
    }

    private func show(_ composer: UUID, _ text: String) -> String { voice.show(key, in: composer, text) {} }

    /// All the words of the take so far. Answers what the composer holds then, `field` before.
    private func say(_ words: String, over field: String, in composer: UUID? = nil) -> String {
        voice.setLive(words)
        return voice.fill(key, field, by: composer ?? a) ?? field
    }

    private func recovered(_ text: String) -> DictationRecording {
        var take = DictationRecording(originKey: key, originLabel: nil, language: .auto)
        take.text = text
        take.state = .transcribed
        return take
    }

    // MARK: The composer goes away and comes back

    func testTheWordsWaitUntilTheDraftIsBack() {
        start("hello")
        var text = say("one", over: "hello")
        XCTAssertEqual(text, "hello one")
        // Another chat is opened over the new chat.
        text = voice.leave(key, text, by: a, covered: true) ?? ""
        XCTAssertEqual(text, "hello")
        voice.setLive("one two")
        XCTAssertNil(voice.fill(key, text, by: a), "words entered a composer that is covered")
        voice.deliver("One two three.")
        XCTAssertNil(voice.fill(key, text, by: a))
        XCTAssertEqual(MobileKeptDraft.text(key), "hello")
        // The new chat is built again: what was typed comes first, then the whole take, once.
        let kept = MobileKeptDraft.restored(field: "", kept: MobileKeptDraft.text(key), again: false)
        text = show(b, kept)
        XCTAssertEqual(text, "hello One two three.")
        XCTAssertEqual(MobileKeptDraft.text(key), text, "a kill now keeps them")
        XCTAssertEqual(voice.fill(key, text, by: b), text)
    }

    func testTheSameComposerGoesOnWithTheTake() {
        start("hello")
        var text = say("one", over: "hello")
        text = voice.leave(key, text, by: a, covered: true) ?? ""
        voice.setLive("one two")
        text = show(a, MobileKeptDraft.restored(field: text, kept: MobileKeptDraft.text(key), again: true))
        XCTAssertEqual(text, "hello one two")
        XCTAssertEqual(say("one two three", over: text), "hello one two three")
    }

    /// SwiftUI shows a composer built again before the old one goes.
    func testAComposerBuiltAgainTakesTheWordsOver() {
        start("hello")
        let old = say("one", over: "hello")
        XCTAssertEqual(show(b, "hello"), "hello one")
        voice.setLive("one two")
        XCTAssertNil(voice.fill(key, old, by: a))
        XCTAssertNil(voice.typed(old, in: key, by: a), "the old one keeps its text over the new one")
        XCTAssertNil(voice.leave(key, old, by: a))
        XCTAssertTrue(voice.shows(key, b))
        XCTAssertEqual(voice.fill(key, "hello one", by: b), "hello one two")
    }

    func testTheKeptDraftComesBackBeforeWhatTheScreenAdds() {
        func back(_ field: String, _ kept: String, again: Bool = false) -> String {
            MobileKeptDraft.restored(field: field, kept: kept, again: again)
        }
        XCTAssertEqual(back("", "kept"), "kept")
        XCTAssertEqual(back("kept", "kept"), "kept")
        XCTAssertEqual(back("a template", "kept"), "kept\n\na template")
        XCTAssertEqual(back("a template", ""), "a template")
        XCTAssertEqual(back("before", "given back since", again: true), "given back since")
        XCTAssertEqual(back("sent", "", again: true), "", "a message that left meanwhile")
    }

    // MARK: What the draft keeps

    /// The app can be killed at any word: the draft has what was typed, once, then the whole take from its last word on.
    func testTheDraftNeverHoldsLiveWords() {
        start("typed")
        var text = say("one two", over: "typed")
        XCTAssertEqual(voice.typed(text, in: key, by: a), "typed")
        voice.deliver("one two") // the field does not change at the end of this take
        XCTAssertEqual(voice.typed(text, in: key, by: a), "typed", "written at the next update, they would be there twice")
        text = voice.fill(key, text, by: a) ?? ""
        XCTAssertEqual(text, "typed one two")
        XCTAssertEqual(MobileKeptDraft.text(key), "typed one two")
        XCTAssertEqual(voice.typed(text, in: key, by: a), "typed one two")
    }

    // MARK: The person types during a take

    func testWhatIsTypedAfterTheWordsStays() {
        start("typed")
        var text = say("one", over: "typed") + " and more"
        text = say("one two", over: text)
        XCTAssertEqual(text, "typed one two and more")
        voice.deliver("One two.")
        XCTAssertEqual(voice.fill(key, text, by: a), "typed One two. and more")
    }

    func testACorrectedWordStaysAlsoAfterAnotherChat() {
        start("hello")
        XCTAssertEqual(say("one too", over: "hello"), "hello one too")
        let corrected = "hello one two"
        XCTAssertEqual(voice.typed(corrected, in: key, by: a), corrected, "the person wrote it, a kill keeps it")
        var text = say("one too three", over: corrected)
        XCTAssertEqual(text, "hello one two three")
        text = voice.leave(key, text, by: a) ?? ""
        XCTAssertEqual(text, corrected)
        text = show(b, text)
        XCTAssertEqual(text, "hello one two three")
        XCTAssertEqual(say("one too three four", over: text, in: b), "hello one two three four")
    }

    // MARK: Words of another take

    func testRecoveredWordsGoBeforeTheTakeInProgress() {
        start("hello")
        var text = say("one", over: "hello")
        voice.deliver(recovered("earlier"), to: key)
        text = voice.fill(key, text, by: a) ?? ""
        XCTAssertEqual(text, "hello earlier one")
        XCTAssertEqual(MobileKeptDraft.text(key), "hello earlier")
        XCTAssertEqual(say("one two", over: text), "hello earlier one two")
    }

    /// The field holds a queued message: the words said now go there, those recovered for the draft wait for it.
    func testRecoveredWordsStayOutOfAQueuedMessage() {
        let edit = ComposerDraftStore.editKey(chat)
        defer { MobileKeptDraft.save(edit, text: "") }
        MobileKeptDraft.save(key, text: "draft")
        XCTAssertTrue(voice.claim(key, label: "A", phase: .idle))
        _ = voice.show(key, in: a, "queued", kept: edit) {}
        voice.deliver(recovered("earlier"), to: key)
        voice.deliver("Said.")
        XCTAssertEqual(voice.fill(key, "queued", by: a, kept: edit), "queued Said.")
        XCTAssertEqual(MobileKeptDraft.text(edit), "queued Said.")
        XCTAssertEqual(MobileKeptDraft.text(key), "draft")
        XCTAssertEqual(voice.fill(key, "draft", by: a), "draft earlier", "the message is saved, the draft is back")
    }

    // MARK: Sent during a take, then the chat was left

    /// The chat is `chat`, its draft "typed", and its take ended with "Said.".
    private func leaveAfterASend(_ sent: Set<UUID>) {
        MobileKeptDraft.save(chat, text: "typed")
        XCTAssertTrue(voice.claim(chat, label: "A", phase: .idle))
        voice.deliver("Said.")
        let message = OutboxMessage(threadId: chat, text: "> quote\n\n" + MobileSendAfterDictation.words)
        MobileSendAfterDictation.finish(chat, message: message, sent: sent, store: store, voice: voice)
    }

    private var left: [OutboxMessage] { MessageOutbox.shared.messages(for: chat) }
    private var told: [AppNotice] {
        NoticeCenter.shared.pendingNotices.filter { $0.title == "Message kept as a draft" && !before.contains($0.id) }
    }

    private func image() throws -> AssetRef {
        try JSONDecoder().decode(AssetRef.self, from: Data(#"{"hash_blake3":"h","filename":"a.png","mime":"image/png","size_bytes":1}"#.utf8))
    }

    func testTheMessageWaitsForItsFiles() throws {
        let queue = MobileScreensUploadQueue.of(chat), file = queue.add(filename: "a.png", mime: "image/png", data: Data())
        leaveAfterASend([file])
        XCTAssertTrue(left.isEmpty, "it left without its image")
        XCTAssertEqual(MobileKeptDraft.text(chat), "typed Said.", "a kill now keeps the words")
        queue.finish(file, ref: try image())
        XCTAssertEqual(left.map(\.text), ["> quote\n\ntyped Said."])
        XCTAssertEqual(left.first?.attachments?.map(\.filename), ["a.png"])
        XCTAssertEqual(MobileKeptDraft.text(chat), "")
    }

    func testTheMessageStaysWhenAFileFailedSince() {
        let queue = MobileScreensUploadQueue.of(chat), file = queue.add(filename: "a.png", mime: "image/png", data: Data())
        queue.fail(file, "no network")
        leaveAfterASend([file])
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(MobileKeptDraft.text(chat), "typed Said.")
        XCTAssertEqual(told.map(\.threadId), [chat])
    }

    /// The person saw it failed before the tap: it stays there with its Retry.
    func testAFileThatHadFailedHoldsNothingBack() {
        let queue = MobileScreensUploadQueue.of(chat), file = queue.add(filename: "a.png", mime: "image/png", data: Data())
        queue.fail(file, "no network")
        leaveAfterASend([])
        XCTAssertEqual(left.map(\.text), ["> quote\n\ntyped Said."])
        XCTAssertEqual(queue.items.map(\.id), [file])
    }

    /// A new chat has no address yet: its words are in its own draft, once.
    func testANewChatLeftBehindStaysADraft() {
        start("typed")
        _ = say("said", over: "typed")
        voice.deliver("Said.")
        MobileSendAfterDictation.finish(key, message: nil, store: store, voice: voice)
        XCTAssertEqual(MobileKeptDraft.text(key), "typed Said.")
        XCTAssertNil(voice.pending[key])
        XCTAssertEqual(told.map(\.threadId), [nil])
    }

    /// The chat is on screen again when its message leaves: its composer lets it go too.
    func testTheComposerThatCameBackIsEmptied() {
        @MainActor final class Composer { var emptied = 0 }
        let composer = Composer()
        _ = voice.show(chat, in: a, "typed") { composer.emptied += 1 }
        leaveAfterASend([])
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(composer.emptied, 1)
        XCTAssertEqual(MobileKeptDraft.text(chat), "")
    }
}
