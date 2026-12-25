@testable import FondationKit
import Foundation
import Testing

/// A message that waits in the composer, then leaves by itself (#25).
@MainActor
struct HeldSendTests {
    /// What the message waits for, and what became of it.
    @MainActor
    final class Door {
        var closed = true
        var reads = 0
        /// Reads made while the notice was on screen.
        var readsWithNotice = 0
        var left = 0
        var took: [[String]] = []
    }

    private let held = HeldSend(tick: .milliseconds(1))
    private let door = Door()

    private func send() -> Bool { held.hold("Hi", while: { door.closed }, then: { door.left += 1 }) }

    private func untilItLeaves() async {
        while held.text != nil { await Task.yield() }
    }

    @Test func withNothingToWaitForItIsNotHeld() {
        door.closed = false
        let holds = send()
        #expect(!holds && held.text == nil && door.left == 0) // the caller sends it
    }

    @Test func itLeavesOnceByItself() async {
        let holds = send()
        #expect(holds && held.text == "Hi" && door.left == 0)
        // Return pressed again while it waits: still one message.
        let again = send()
        #expect(again)
        door.closed = false
        await untilItLeaves()
        #expect(door.left == 1 && !held.shows)
    }

    @Test func cancelledItStaysInTheComposer() async throws {
        let holds = send()
        held.cancel()
        #expect(holds && held.text == nil)
        door.closed = false
        try await Task.sleep(for: .milliseconds(30))
        #expect(door.left == 0)
        // Nothing of the first try is left: the next Return sends at once.
        let again = send()
        #expect(!again)
    }

    /// Under 0.4 s (four ticks) nothing is shown.
    @Test func aShortWaitShowsNothing() async {
        let holds = held.hold("Hi", while: {
            door.reads += 1
            if held.shows { door.readsWithNotice += 1 }
            return door.reads < 4
        }, then: { door.left += 1 })
        await untilItLeaves()
        #expect(holds && door.left == 1 && door.readsWithNotice == 0)
    }

    /// The files arrive just after the notice came: it stays half a second (five ticks), it does not blink.
    @Test func aNoticeStaysLongEnoughToBeRead() async {
        let holds = held.hold("Hi", while: {
            if held.shows { door.readsWithNotice += 1 }
            return !held.shows
        }, then: { door.left += 1 })
        await untilItLeaves()
        #expect(holds && door.left == 1 && door.readsWithNotice >= 5)
    }

    /// Return pressed while an image is on its way: the message waits for it and takes it along.
    @Test func aMessageLeavesWithTheImageItWaitedFor() async {
        let desk = DraftUploadQueueTests.Desk(), queue = DraftUploadQueue()
        let picked = Task {
            await queue.add([URL(fileURLWithPath: "/tmp/a.png")], to: "A",
                            send: { await desk.send($0) }, join: { desk.join($0, $1) })
        }
        await desk.began("a.png")
        let files = queue.wait(for: "A")
        let holds = held.hold("Look", while: { files.holds }, then: {
            if !files.lost { door.left += 1 }
            door.took = desk.joined["A"] ?? []
        })
        #expect(holds && door.left == 0)
        await desk.end("a.png")
        await picked.value
        await untilItLeaves()
        #expect(door.left == 1 && door.took == [["a.png"]])
    }

    /// The upload fails while the message waits: the message stays in the composer, it does not leave without its
    /// image and does not wait for ever.
    @Test func aFailedImageKeepsTheMessageInTheComposer() async {
        let desk = DraftUploadQueueTests.Desk(), queue = DraftUploadQueue()
        let picked = Task {
            await queue.add([URL(fileURLWithPath: "/tmp/a.png")], to: "A",
                            send: { await desk.send($0) }, join: { desk.join($0, $1) })
        }
        await desk.began("a.png")
        let files = queue.wait(for: "A")
        let holds = held.hold("Look", while: { files.holds }, then: { if !files.lost { door.left += 1 } })
        await desk.end("a.png", ok: false)
        await picked.value
        await untilItLeaves()
        #expect(holds && door.left == 0 && desk.joined.isEmpty)
        #expect(queue.files(of: "A").map(\.failed) == [true]) // still there, with its Retry
        // Sent again as it is: nothing to wait for, the person saw that the image is not in it.
        let again = queue.wait(for: "A")
        #expect(!again.holds && !again.lost)
    }
}
