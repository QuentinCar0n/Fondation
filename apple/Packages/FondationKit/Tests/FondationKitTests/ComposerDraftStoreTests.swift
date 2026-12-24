@testable import FondationKit
import Foundation
import Observation
import Testing

/// Unsent text per chat, kept on the device (#16).
@MainActor
struct ComposerDraftStoreTests {
    private let disk = DeviceStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)"), earlier: nil)

    private func open(_ delay: Duration = .milliseconds(1)) -> ComposerDraftStore { ComposerDraftStore(disk: disk, writeDelay: delay) }

    @Test func eachChatKeepsItsDraftAcrossAKill() async throws {
        let s = open()
        s.save("A", .init(text: "for A"))
        s.save("B", .init(text: "", attachments: [AssetRef(hashBlake3: "h", filename: "f", mime: "m", sizeBytes: 1)]))
        // No flush: the app is killed while typing. The write the store planned itself, however late a busy Mac runs it.
        try await #require(s.pendingWrite).value
        let next = open()
        #expect(next.draft("A")?.text == "for A" && next.draft("B")?.attachments.count == 1)
        #expect(next.unsent == ["A", "B"])
    }

    /// Drafts the Mac saved in UserDefaults before this version, written as it wrote them.
    @Test func theDraftsOfTheVersionBeforeAreKept() throws {
        let earlier = UserDefaults(suiteName: "drafts-\(UUID().uuidString)")!
        earlier.set(Data(#"{"A":{"text":"old words","attachments":[]}}"#.utf8), forKey: "fondation.threadDrafts.v1")
        let disk = DeviceStore(folder: disk.folder, earlier: earlier)
        let s = ComposerDraftStore(disk: disk)
        #expect(s.draft("A")?.text == "old words" && s.unsent == ["A"])
        s.save("B", .init(text: "new"))
        s.flush()
        #expect(earlier.object(forKey: "fondation.threadDrafts.v1") == nil)
        let next = ComposerDraftStore(disk: disk)
        #expect(next.draft("A")?.text == "old words" && next.draft("B")?.text == "new")
    }

    @Test func theLastWordsAreWrittenWhenTheAppLeavesTheFront() {
        let s = open(.seconds(60))
        s.save("A", .init(text: "one"))
        s.save("A", .init(text: "one two"))
        #expect(open().draft("A") == nil)
        s.flush()
        #expect(open().draft("A")?.text == "one two")
    }

    /// Seen on the bench (DV1): the app was killed right after a send, and the sent words were back in the composer.
    @Test func aMessageThatLeftDoesNotComeBackAsADraft() {
        let s = open(.seconds(60))
        s.save("A", .init(text: "sent"))
        s.flush()
        s.save("A", .init(text: ""))
        #expect(open().draft("A") == nil)
    }

    @Test func anEmptyComposerHasNoDraft() {
        let s = open()
        s.save("A", .init(text: "x"))
        s.save("A", .init(text: " \n"))
        s.flush()
        #expect(!s.hasDraft("A") && open().drafts.isEmpty)
    }

    /// The lists read `unsent`: typing must not redraw them.
    @Test func typingDoesNotTouchTheListOfDrafts() {
        let s = open()
        s.save("A", .init(text: "a"))
        let changed = Flag()
        withObservationTracking { _ = s.hasDraft("A") } onChange: { changed.on = true }
        s.save("A", .init(text: "ab"))
        #expect(!changed.on)
        s.save("A", .init(text: ""))
        #expect(changed.on)
    }

    @Test func aDictationEndsInTheDraftOfItsChat() {
        let s = open()
        s.save("A", .init(text: "Hello", projectId: "p"))
        s.edit("A") { $0 + " world" }
        #expect(s.draft("A") == .init(text: "Hello world", projectId: "p"))
    }

    final class Flag: @unchecked Sendable { var on = false }
}
