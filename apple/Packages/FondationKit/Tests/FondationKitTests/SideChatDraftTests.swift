@testable import FondationKit
import Foundation
import Testing

/// What the field of the side chat holds while its files are on their way (#25).
extension ChatReliabilityClientTests {
    /// A host that takes the file, or not, and every message.
    private func host(takesFiles: Bool = true) {
        ChatReliabilityStub.reset { r in
            guard r.path == "/api/assets" else { return r.path == "/api/dispatch" ? (200, Data("{}".utf8)) : (404, Data()) }
            return takesFiles ? (200, Data(#"{"hash_blake3":"h1","filename":"notes.txt","mime":"text/plain","size_bytes":5}"#.utf8)) : (500, Data())
        }
    }

    private func file() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: file)
        return file
    }

    /// `words` sent to the side chat of a chat while its file is on its way. `meanwhile` happens before the end of the upload.
    private func send(_ words: String, _ s: FondationStoreViewModel, followUp: String? = nil, meanwhile: () -> Void) async throws -> SideChatDraft {
        let chat = "chat-\(UUID().uuidString)", file = try file()
        (s.selectedThreadId, s.sideChatThreadId) = (chat, "side-of-\(chat)")
        let draft = SideChatDraft.of(chat)
        draft.text = words
        async let up: Void = draft.upload([file], s)
        while draft.uploading == 0 { await Task.yield() }
        draft.send(s, followUp: followUp)
        #expect(draft.waiting != nil && draft.text == words, "it waits for its file, and its words stay in the field")
        #expect(draft.waiting?.message.followUp == followUp, "the choice made at the tap goes with it (#11)")
        meanwhile()
        await up
        for _ in 0..<200 where Self.dispatched().isEmpty && draft.waiting == nil && draft.text.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        return draft
    }

    /// The panel turned to the side chat of another chat, or closed: the message still goes to its own.
    @Test func aSideChatMessageWaitsForItsFileAndGoesToItsOwnSideChat() async throws {
        let s = store()
        host()
        var own = ""
        let draft = try await send("what is this?", s, followUp: "queue") {
            own = s.sideChatThreadId ?? ""
            (s.selectedThreadId, s.sideChatThreadId) = ("elsewhere", "side-of-elsewhere")
        }
        let sent = Self.dispatched()
        #expect(sent.count == 1 && sent[0]["thread_id"] as? String == own)
        #expect((sent.first?["attachments"] as? [[String: Any]])?.map { $0["hash_blake3"] as? String } == ["h1"])
        #expect(draft.text.isEmpty && draft.files.isEmpty && draft.waiting == nil)
        #expect(SideChatDraft.of("elsewhere").text.isEmpty)
    }

    @Test func wordsChangedWhileTheyWaitDoNotLeaveByThemselves() async throws {
        let s = store()
        host()
        let draft = try await send("what is", s) { SideChatDraft.of(s.selectedThreadId).text = "what is this?" }
        #expect(Self.dispatched().isEmpty)
        #expect(draft.text == "what is this?" && draft.files.map(\.filename) == ["notes.txt"])
    }

    @Test func aFileThatFailsKeepsTheMessageInItsField() async throws {
        let s = store()
        host(takesFiles: false)
        let draft = try await send("what is this?", s) {}
        #expect(Self.dispatched().isEmpty)
        #expect(draft.text == "what is this?" && draft.files.isEmpty && draft.waiting == nil)
    }
}
