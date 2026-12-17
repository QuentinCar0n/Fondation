import ComputerHelperCore
import Foundation
import Synchronization
import Testing

@testable import FondationVM

struct GuestModeTests {
    @Test func guestModeNeedsVmmAndMarker() {
        #expect(GuestMode.detect(vmmPresent: true, markerExists: true))
        #expect(!GuestMode.detect(vmmPresent: true, markerExists: false))
        #expect(!GuestMode.detect(vmmPresent: false, markerExists: true))
        #expect(!GuestMode.detect(vmmPresent: false, markerExists: false))
    }

    @Test func markerLivesInFondationGuest() {
        #expect(GuestMode.markerURL.path.hasSuffix("/Application Support/FondationGuest/guest.json"))
    }

    @Test func protocolConstants() {
        #expect(GuestProtocol.port == 7100)
        #expect(GuestProtocol.version == 1)
    }

    @Test func neverCaptureLineHasNoToken() throws {
        let line = GuestClient.neverCaptureLine(["com.a", "com.b"])
        let req = try JSONDecoder().decode(HelperRequest.self, from: line)
        #expect(req.token == nil)
        #expect(req.tool == "never_capture")
        #expect(req.args == .object(["bundleIds": .array([.string("com.a"), .string("com.b")])]))
        #expect(req.workspace == .session)
    }

    /// The guest client against a real host link over pipes: hello, welcome applied through the
    /// handler, a relayed request answered, a hello update when a permission changes.
    @Test func guestClientServesTheHostLink() async throws {
        let pipes = PipePair()
        let handled = Mutex<[HelperRequest]>([])
        let screenRecording = Mutex(false)
        let client = GuestClient(
            handler: { line in
                let req = try? JSONDecoder().decode(HelperRequest.self, from: line)
                if let req { handled.withLock { $0.append(req) } }
                return Data(reply(req?.id ?? "", req?.tool ?? "").utf8)
            },
            hello: {
                GuestHello(
                    protocolVersion: GuestProtocol.version, helperVersion: "1.0", accessibility: true,
                    screenRecording: screenRecording.withLock { $0 })
            })
        let session = Task {
            await client.session(read: pipes.guestRead, write: pipes.guestWrite, pollInterval: .milliseconds(20))
        }
        defer { session.cancel() }

        let link = pipes.link()
        let hello = try await link.handshake(vmId: "vm_a", neverCapture: ["com.secret"], hostHelperVersion: "1.0")
        #expect(hello.accessibility && !hello.screenRecording)
        #expect(await !link.outdated)

        let answer = try await link.forward(Data(#"{"id":"r7","tool":"screenshot","args":{},"workspace":{"kind":"session"}}"#.utf8))
        #expect(String(decoding: answer, as: UTF8.self) == reply("r7", "screenshot"))
        let seen = handled.withLock { $0 }
        #expect(seen.map(\.tool) == ["never_capture", "screenshot"])
        #expect(seen.first?.args["bundleIds"] == .array([.string("com.secret")]))

        let updates = AsyncStream<GuestHello>.makeStream()
        await link.setOnHello { updates.continuation.yield($0) }
        screenRecording.withLock { $0 = true }
        var it = updates.stream.makeAsyncIterator()
        #expect(await it.next()?.screenRecording == true)
    }

    /// The guest drops a connection whose first line is not a welcome.
    @Test func guestClientDropsABadWelcome() async throws {
        let pipes = PipePair()
        let client = GuestClient(
            handler: { _ in Data() },
            hello: { GuestHello(protocolVersion: 1, helperVersion: "1.0", accessibility: true, screenRecording: true) })
        let host = FakeGuest(read: pipes.hostRead, write: pipes.hostWrite)
        let session = Task { await client.session(read: pipes.guestRead, write: pipes.guestWrite) }
        #expect(try await host.nextObject()["hello"] != nil)
        host.send(#"{"id":"r1","tool":"click"}"#)
        await session.value
    }
}
