@testable import FondationKit
import Foundation
import Testing

private func file(_ name: String) -> AssetRef {
    AssetRef(hashBlake3: "hash of \(name)", filename: name, mime: "image/png", sizeBytes: 1)
}

private func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/\(name)") }

/// Files of the composer on their way to the daemon, each for its own draft (#25).
@MainActor
struct DraftUploadQueueTests {
    /// The daemon and the drafts: an upload ends when the test says it.
    @MainActor
    final class Desk {
        private(set) var started: [String] = []
        /// What each draft received, one list per join.
        private(set) var joined: [String: [[String]]] = [:]
        private var gates: [String: CheckedContinuation<Bool, Never>] = [:]

        func send(_ entry: DraftUploadQueue.Entry) async -> AssetRef? {
            let name = entry.url.lastPathComponent
            started.append(name)
            let ok = await withCheckedContinuation { gates[name] = $0 }
            return ok ? file(name) : nil
        }

        func join(_ files: [AssetRef], _ draft: String) { joined[draft, default: []].append(files.map(\.filename)) }

        func began(_ name: String) async {
            while gates[name] == nil { await Task.yield() }
        }

        func end(_ name: String, ok: Bool = true) async {
            await began(name)
            gates.removeValue(forKey: name)?.resume(returning: ok)
        }
    }

    private let queue = DraftUploadQueue()
    private let desk = Desk()

    private func pick(_ names: [String], for draft: String) -> Task<Void, Never> {
        Task { [queue, desk] in
            await queue.add(names.map(url), to: draft, send: { await desk.send($0) }, join: { desk.join($0, $1) })
        }
    }

    private func names(_ draft: String) -> [String] { queue.files(of: draft).map(\.url.lastPathComponent) }

    @Test func filesPickedTogetherShowTogetherAndJoinTogether() async {
        let picked = pick(["a", "b", "c"], for: "A")
        await desk.began("a")
        #expect(names("A") == ["a", "b", "c"])
        #expect(desk.started == ["a"]) // still one upload at a time
        await desk.end("a")
        await desk.end("b")
        await desk.began("c")
        #expect(names("A") == ["a", "b", "c"] && desk.joined.isEmpty)
        await desk.end("c")
        await picked.value
        #expect(queue.entries.isEmpty && desk.joined == ["A": [["a", "b", "c"]]])
    }

    @Test func aMessageWaitsForTheFilesOfItsDraftOnly() async {
        let a = pick(["a"], for: "A"), b = pick(["b"], for: "B")
        await desk.began("a")
        await desk.began("b")
        #expect(queue.waiting(for: "A").count == 1 && queue.waiting(for: "C").isEmpty)
        #expect(names("A") == ["a"] && names("B") == ["b"])
        await desk.end("a")
        await a.value
        #expect(queue.waiting(for: "A").isEmpty && queue.waiting(for: "B").count == 1)
        await desk.end("b")
        await b.value
    }

    /// Sent with two files on their way, one fails: told at once, not when the other is there.
    @Test func aFileThatFailsAfterTheSendEndsTheWait() async {
        let picked = pick(["a", "b"], for: "A")
        await desk.began("a")
        let sent = queue.wait(for: "A"), other = queue.wait(for: "B")
        #expect(sent.holds && !sent.lost && !other.holds)
        await desk.end("a", ok: false)
        await desk.began("b")
        #expect(sent.lost && !sent.holds && !other.lost)
        // Sent again as it is: the message waits for the second file and leaves without the first.
        let again = queue.wait(for: "A")
        #expect(again.holds && !again.lost)
        await desk.end("b")
        await picked.value
        #expect(!again.holds && !again.lost && desk.joined == ["A": [["b"]]])
    }

    @Test func aFailedFileHoldsNothingBackThenItsRetryJoinsItsDraft() async throws {
        let picked = pick(["a", "b"], for: "A")
        await desk.end("a", ok: false)
        await desk.end("b")
        await picked.value
        #expect(queue.waiting(for: "A").isEmpty && desk.joined == ["A": [["b"]]])
        let left = try #require(queue.files(of: "A").first)
        #expect(left.failed && names("A") == ["a"])

        let again = Task { [queue, desk] in
            await queue.retry(left.id, send: { await desk.send($0) }, join: { desk.join($0, $1) })
        }
        await desk.began("a")
        #expect(queue.waiting(for: "A").count == 1)
        await desk.end("a")
        await again.value
        #expect(queue.entries.isEmpty && desk.joined == ["A": [["b"], ["a"]]])
    }

    /// The person went to chat B while a file of chat A was on its way.
    @Test func aFileJoinsItsOwnDraftWhateverChatIsOnScreen() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("uploads-\(UUID().uuidString)")
        let drafts = ComposerDraftStore(disk: DeviceStore(folder: folder, earlier: nil))
        drafts.save("A", .init(text: "about A"))
        drafts.save("B", .init(text: "about B"))
        let picked = Task { [queue, desk] in
            await queue.add([url("a")], to: "A", send: { await desk.send($0) }, join: { drafts.attach($0, to: $1) })
        }
        await desk.began("a")
        #expect(names("B").isEmpty)
        await desk.end("a")
        await picked.value
        #expect(drafts.draft("A") == .init(text: "about A", attachments: [file("a")]))
        #expect(drafts.draft("B") == .init(text: "about B"))
        // The new chat had no draft yet: the file starts one, in its project.
        drafts.attach([file("n")], to: "new", projectId: "p")
        #expect(drafts.draft("new") == .init(text: "", attachments: [file("n")], projectId: "p"))
    }

    /// The open chat changes a moment before the text does: a message of A that waited must not leave with the
    /// text of B, nor before its own text is kept.
    @Test func betweenTwoChatsTheFieldShowsNeither() {
        func shows(open: String, field: String?) -> Bool? { ComposerDraftStore.shows("A", open: open, field: field) }
        #expect(shows(open: "A", field: "A") == true)
        #expect(shows(open: "B", field: "B") == false)
        #expect(shows(open: "A", field: "B") == nil) // back in A, B still in the field
        #expect(shows(open: "B", field: "A") == nil) // A left, its text not kept yet
    }

    @Test func aRemovedFileNeverJoins() async {
        let picked = pick(["a", "b", "c"], for: "A")
        await desk.began("a")
        for entry in queue.entries where entry.url.lastPathComponent != "c" { queue.remove(entry.id) }
        await desk.end("a") // its upload ends, nobody wants it any more
        await desk.end("c")
        await picked.value
        #expect(desk.started == ["a", "c"] && desk.joined == ["A": [["c"]]])
    }

    @Test func aDiscardedDraftKeepsNoFileForTheNextOne() async {
        let picked = pick(["a"], for: "new"), other = pick(["b"], for: "A")
        await desk.began("a")
        await desk.began("b")
        queue.removeAll(of: "new")
        await desk.end("a")
        await picked.value
        #expect(desk.joined.isEmpty && names("A") == ["b"])
        await desk.end("b")
        await other.value
    }

    /// A message left without a failed file: the chat it opened shows the file and its Retry, not the next new chat.
    @Test func aFailedFileFollowsTheFirstMessageIntoItsChat() async throws {
        let picked = pick(["a"], for: "new")
        await desk.end("a", ok: false)
        await picked.value
        queue.move(from: "new", to: "T")
        #expect(names("new").isEmpty && names("T") == ["a"])
        let id = try #require(queue.entries.first?.id)
        let again = Task { [queue, desk] in
            await queue.retry(id, send: { await desk.send($0) }, join: { desk.join($0, $1) })
        }
        await desk.end("a")
        await again.value
        #expect(desk.joined == ["T": [["a"]]])
    }

    @Test func progressNeverGoesBack() async throws {
        let picked = pick(["a"], for: "A")
        await desk.began("a")
        let id = try #require(queue.entries.first?.id)
        queue.setProgress(id, 0.6)
        queue.setProgress(id, 0.4)
        #expect(queue.entries.first?.progress == 0.6)
        queue.setProgress(id, 3)
        #expect(queue.entries.first?.progress == 1)
        await desk.end("a")
        await picked.value
    }

    /// Two equal files made two chips with one identity: removing one removed both.
    @Test func theSameFileAddedTwiceIsOneFile() {
        let a = file("a")
        let copy = AssetRef(hashBlake3: a.hashBlake3, filename: "copy", mime: a.mime, sizeBytes: a.sizeBytes)
        #expect([a].addingFiles([a]) == [a])
        #expect([a].addingFiles([copy, a, copy]) == [a, copy]) // another name: its own chip
        #expect([AssetRef]().addingFiles([a, a]) == [a])
    }
}
