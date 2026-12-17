import ComputerHelperCore
import Foundation
import Synchronization
import Testing

@testable import FondationVM

// MARK: Pipe support

/// Lines read from a handle, handed out one by one.
actor LineInbox {
    private var buffer: [Data] = []
    private var waiters: [CheckedContinuation<Data?, Never>] = []
    private var ended = false

    init(_ handle: FileHandle) {
        let lines = LineIO.lines(handle)
        Task { [weak self] in
            do {
                for try await line in lines { await self?.push(line) }
            } catch {}
            await self?.finish()
        }
    }

    private func push(_ line: Data) {
        if waiters.isEmpty { buffer.append(line) } else { waiters.removeFirst().resume(returning: line) }
    }

    private func finish() {
        ended = true
        for w in waiters { w.resume(returning: nil) }
        waiters = []
    }

    /// The next line, nil at end of file.
    func next() async -> Data? {
        if !buffer.isEmpty { return buffer.removeFirst() }
        if ended { return nil }
        return await withCheckedContinuation { waiters.append($0) }
    }
}

/// The guest end of a pipe pair, written by hand.
final class FakeGuest: Sendable {
    let inbox: LineInbox
    let out: FileHandle

    init(read: FileHandle, write: FileHandle) {
        inbox = LineInbox(read)
        out = write
    }

    func send(_ line: String) { out.write(Data((line + "\n").utf8)) }

    func sendHello(protocolVersion: Int = GuestProtocol.version, helperVersion: String = "1.0", ax: Bool = true, sr: Bool = true) {
        send(#"{"hello":{"protocolVersion":\#(protocolVersion),"helperVersion":"\#(helperVersion)","accessibility":\#(ax),"screenRecording":\#(sr)}}"#)
    }

    /// Next line as a JSON object.
    func nextObject() async throws -> [String: JSONValue] {
        let line = try #require(await inbox.next())
        guard case .object(let o) = try JSONDecoder().decode(JSONValue.self, from: line) else {
            Issue.record("not an object")
            throw CancellationError()
        }
        return o
    }

    /// Closes the guest's write end: the host reads end of file.
    func hangUp() { try? out.close() }
}

/// Host and guest ends of two pipes.
struct PipePair {
    let toGuest = Pipe()
    let toHost = Pipe()

    var hostRead: FileHandle { toHost.fileHandleForReading }
    var hostWrite: FileHandle { toGuest.fileHandleForWriting }
    var guestRead: FileHandle { toGuest.fileHandleForReading }
    var guestWrite: FileHandle { toHost.fileHandleForWriting }

    func link(
        timeout: Duration = .seconds(5), helloTimeout: Duration = .seconds(5),
        helloUpdateInterval: Duration = GuestProtocol.helloUpdateInterval
    ) -> GuestLink {
        GuestLink(
            read: hostRead, write: hostWrite, timeout: timeout, helloTimeout: helloTimeout,
            helloUpdateInterval: helloUpdateInterval)
    }

    func guest() -> FakeGuest { FakeGuest(read: guestRead, write: guestWrite) }
}

/// A link past its handshake, with its fake guest (the welcome line already read).
func connectedLink(
    timeout: Duration = .seconds(5), helloUpdateInterval: Duration = GuestProtocol.helloUpdateInterval
) async throws -> (GuestLink, FakeGuest, PipePair) {
    let pipes = PipePair()
    let link = pipes.link(timeout: timeout, helloUpdateInterval: helloUpdateInterval)
    let guest = pipes.guest()
    guest.sendHello()
    _ = try await link.handshake(vmId: "vm_a", neverCapture: [], hostHelperVersion: "1.0")
    _ = try await guest.nextObject()
    return (link, guest, pipes)
}

func reply(_ id: String, _ tool: String) -> String {
    #"{"id":"\#(id)","ok":true,"result":{"tool":"\#(tool)"}}"#
}

// MARK: Tests

struct GuestLinkTests {
    @Test func helloWithOtherProtocolVersionIsRefused() async throws {
        let pipes = PipePair()
        let link = pipes.link()
        let guest = pipes.guest()
        guest.sendHello(protocolVersion: 2)
        await #expect(throws: VMError.guestOutdated) {
            try await link.handshake(vmId: "vm_a", neverCapture: [], hostHelperVersion: "1.0")
        }
        #expect(await !link.isConnected)
        await link.waitClosed()
        await #expect(throws: VMError.guestUnavailable) { try await link.forward(Data(#"{"id":"r1"}"#.utf8)) }
    }

    @Test func welcomeCarriesNeverCaptureList() async throws {
        let pipes = PipePair()
        let link = pipes.link()
        let guest = pipes.guest()
        guest.sendHello(helperVersion: "1.0", ax: true, sr: false)
        let hello = try await link.handshake(
            vmId: "vm_a", neverCapture: ["com.bitwarden.desktop", "com.apple.keychainaccess"], hostHelperVersion: "1.1")
        #expect(hello == GuestHello(protocolVersion: 1, helperVersion: "1.0", accessibility: true, screenRecording: false))
        #expect(await link.isConnected)
        // Another helper version is a warning only.
        #expect(await link.outdated)
        let line = try #require(await guest.inbox.next())
        let welcome = try JSONDecoder().decode(WelcomeLine.self, from: line).welcome
        #expect(welcome == GuestWelcome(vmId: "vm_a", neverCapture: ["com.bitwarden.desktop", "com.apple.keychainaccess"]))
    }

    @Test func silentGuestFailsTheHandshake() async throws {
        let pipes = PipePair()
        let link = pipes.link(helloTimeout: .milliseconds(100))
        _ = pipes.guest()
        await #expect(throws: VMError.guestUnavailable) {
            try await link.handshake(vmId: "vm_a", neverCapture: [], hostHelperVersion: "1.0")
        }
        #expect(await !link.isConnected)
    }

    @Test func unreadableHelloClosesTheLink() async throws {
        let pipes = PipePair()
        let link = pipes.link()
        let guest = pipes.guest()
        guest.send(#"{"id":"r1","ok":true}"#)
        await #expect(throws: VMError.guestUnavailable) {
            try await link.handshake(vmId: "vm_a", neverCapture: [], hostHelperVersion: "1.0")
        }
    }

    @Test func linkTimeoutGivesGuestUnavailableAndClosesTheLink() async throws {
        let (link, guest, _) = try await connectedLink(timeout: .milliseconds(100))
        await #expect(throws: VMError.guestUnavailable) {
            try await link.forward(Data(#"{"id":"r1","tool":"screenshot"}"#.utf8))
        }
        // The request did reach the guest; the link is closed (the guest helper reconnects).
        #expect(try await guest.nextObject()["id"] == .string("r1"))
        await link.waitClosed()
        #expect(await !link.isConnected)
        await #expect(throws: VMError.guestUnavailable) {
            try await link.forward(Data(#"{"id":"r2","tool":"screenshot"}"#.utf8))
        }
    }

    @Test func oversizedFirstLineClosesTheLinkQuickly() async throws {
        let pipes = PipePair()
        let link = pipes.link(helloTimeout: .seconds(30))
        let guest = pipes.guest()
        let clock = ContinuousClock()
        let start = clock.now
        // No newline, past the first line cap: written on a queue (the pipe fills up).
        let big = Data(repeating: UInt8(ascii: "a"), count: GuestProtocol.maxFirstLineBytes + 1024)
        let out = guest.out
        DispatchQueue.global().async { try? out.write(contentsOf: big) }
        await #expect(throws: VMError.guestUnavailable) {
            try await link.handshake(vmId: "vm_a", neverCapture: [], hostHelperVersion: "1.0")
        }
        #expect(clock.now - start < .seconds(5))
    }

    @Test func lineReaderCapsFirstAndLaterLines() async throws {
        let pipe = Pipe()
        let lines = LineIO.lines(pipe.fileHandleForReading, firstMaxBytes: 4, maxBytes: 8)
        pipe.fileHandleForWriting.write(Data("abcd\nabcdefgh\nabcdefghi\n".utf8))
        var got: [String] = []
        do {
            for try await line in lines { got.append(String(decoding: line, as: UTF8.self)) }
            Issue.record("no error")
        } catch {
            #expect(error as? LineIOError == .tooLong)
        }
        #expect(got == ["abcd", "abcdefgh"])
        let first = Pipe()
        first.fileHandleForWriting.write(Data("abcde\n".utf8))
        await #expect(throws: LineIOError.tooLong) {
            for try await _ in LineIO.lines(first.fileHandleForReading, firstMaxBytes: 4, maxBytes: 8) {}
        }
    }

    @Test func responsesMatchedById() async throws {
        let (link, guest, _) = try await connectedLink()
        async let first = link.forward(Data(#"{"id":"a","tool":"screenshot"}"#.utf8))
        async let second = link.forward(Data(#"{"id":"b","tool":"app_list"}"#.utf8))
        var seen: [String] = []
        for _ in 0..<2 { seen.append(try await guest.nextObject()["id"]?.stringValue ?? "") }
        #expect(Set(seen) == ["a", "b"])
        // Replies in the other order, with an unknown id in between.
        guest.send(reply("b", "app_list"))
        guest.send(reply("zzz", "click"))
        guest.send(reply("a", "screenshot"))
        let (ra, rb) = try await (first, second)
        #expect(String(decoding: ra, as: UTF8.self) == reply("a", "screenshot"))
        #expect(String(decoding: rb, as: UTF8.self) == reply("b", "app_list"))
    }

    @Test func guestHangUpFailsPendingRequests() async throws {
        let (link, guest, _) = try await connectedLink()
        let pending = Task { try await link.forward(Data(#"{"id":"r1","tool":"screenshot"}"#.utf8)) }
        _ = try await guest.nextObject()
        guest.hangUp()
        await #expect(throws: VMError.guestUnavailable) { try await pending.value }
        await link.waitClosed()
        #expect(await !link.isConnected)
    }

    @Test func duplicateIdIsRefused() async throws {
        let (link, guest, _) = try await connectedLink()
        async let first = link.forward(Data(#"{"id":"r1","tool":"screenshot"}"#.utf8))
        _ = try await guest.nextObject()
        await #expect(throws: VMError.invalidArgs("duplicate request id")) {
            try await link.forward(Data(#"{"id":"r1","tool":"click"}"#.utf8))
        }
        guest.send(reply("r1", "screenshot"))
        _ = try await first
    }

    @Test func laterHelloOfAnotherVersionIsIgnored() async throws {
        let (link, guest, _) = try await connectedLink()
        let updates = AsyncStream<GuestHello>.makeStream()
        await link.setOnHello { updates.continuation.yield($0) }
        guest.sendHello(protocolVersion: 2, ax: false, sr: false)
        guest.sendHello(ax: true, sr: true)
        var it = updates.stream.makeAsyncIterator()
        #expect(await it.next()?.protocolVersion == GuestProtocol.version)
        #expect(await link.hello?.screenRecording == true)
    }

    @Test func laterHellosAreThrottled() async throws {
        let (link, guest, _) = try await connectedLink(helloUpdateInterval: .milliseconds(300))
        let seen = Mutex<[GuestHello]>([])
        await link.setOnHello { h in seen.withLock { $0.append(h) } }
        for i in 0..<20 { guest.sendHello(helperVersion: "v\(i)") }
        try await eventually("last hello delivered") { seen.withLock { $0.last?.helperVersion } == "v19" }
        // The first at once, the newest after the interval; the ones in between are dropped.
        #expect(seen.withLock { $0.map(\.helperVersion) } == ["v0", "v19"])
    }

    @Test func laterHelloUpdatesTheLink() async throws {
        let (link, guest, _) = try await connectedLink()
        let updates = AsyncStream<GuestHello>.makeStream()
        await link.setOnHello { updates.continuation.yield($0) }
        guest.sendHello(ax: true, sr: true)
        var it = updates.stream.makeAsyncIterator()
        let update = await it.next()
        #expect(update?.screenRecording == true)
        #expect(await link.hello?.screenRecording == true)
    }
}
