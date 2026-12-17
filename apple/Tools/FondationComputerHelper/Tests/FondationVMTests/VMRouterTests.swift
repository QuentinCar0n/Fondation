import ComputerHelperCore
import Foundation
import Testing

@testable import FondationVM

/// A manager with one installed VM, running or not.
func managerWithVM(running: Bool) async throws -> (VMManager, String) {
    let manager = VMManager(root: try tempRoot(), backend: FakeBackend())
    let id = try await installedVM(manager)
    if running { _ = try await manager.start(id) }
    return (manager, id)
}

func vmRequest(id: String = "r1", tool: String = "ax_press", vmId: String) -> Data {
    Data(#"{"id":"\#(id)","token":"t","tool":"\#(tool)","args":{"x":1,"label":"OK"},"workspace":{"kind":"vm","vmId":"\#(vmId)"}}"#.utf8)
}

func errorCode(_ line: Data) throws -> (id: String, code: String?) {
    let r = try JSONDecoder().decode(HelperResponse.self, from: line)
    #expect(!r.ok)
    return (r.id, r.error?.code)
}

struct VMRouterTests {
    @Test func routerRewritesWorkspaceAndStripsToken() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let (link, guest, _) = try await connectedLink()
        await router.attach(vmId: vmId, link: link)

        async let answer = router.forward(requestLine: vmRequest(vmId: vmId), vmId: vmId)
        let got = try await guest.nextObject()
        #expect(got["token"] == nil)
        #expect(got["workspace"] == .object(["kind": .string("session")]))
        #expect(got["id"] == .string("r1"))
        #expect(got["tool"] == .string("ax_press"))
        #expect(got["args"] == .object(["x": .int(1), "label": .string("OK")]))
        #expect(Set(got.keys) == ["id", "tool", "args", "workspace"])
        guest.send(reply("r1", "ax_press"))
        #expect(String(decoding: await answer, as: UTF8.self) == reply("r1", "ax_press"))
    }

    @Test func routerAnswersVmNotRunning() async throws {
        let (manager, vmId) = try await managerWithVM(running: false)
        let router = VMRouter(manager: manager)
        let r = try errorCode(await router.forward(requestLine: vmRequest(vmId: vmId), vmId: vmId))
        #expect(r.id == "r1")
        #expect(r.code == "vm_not_running")
    }

    @Test func routerAnswersVmNotFound() async throws {
        let manager = VMManager(root: try tempRoot(), backend: FakeBackend())
        let router = VMRouter(manager: manager)
        let r = try errorCode(await router.forward(requestLine: vmRequest(vmId: "vm_nope"), vmId: "vm_nope"))
        #expect(r == ("r1", "vm_not_found"))
    }

    @Test func routerAnswersGuestUnavailableWithoutLink() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let r = try errorCode(await router.forward(requestLine: vmRequest(vmId: vmId), vmId: vmId))
        #expect(r == ("r1", "guest_unavailable"))
    }

    @Test func guestTimeoutReturnsGuestUnavailable() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let (link, guest, _) = try await connectedLink(timeout: .milliseconds(100))
        await router.attach(vmId: vmId, link: link)
        let clock = ContinuousClock()
        let start = clock.now
        let r = try errorCode(await router.forward(requestLine: vmRequest(vmId: vmId), vmId: vmId))
        #expect(r == ("r1", "guest_unavailable"))
        #expect(clock.now - start < .seconds(3))
        _ = guest
    }

    @Test func routerNeverRelaysControlOrIMessage() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let (link, guest, _) = try await connectedLink()
        await router.attach(vmId: vmId, link: link)
        for tool in ["set_stopped", "never_capture", "ack_user_events", "imessage_poll", "imessage_send", "app_register_child"] {
            let r = try errorCode(await router.forward(requestLine: vmRequest(tool: tool, vmId: vmId), vmId: vmId))
            #expect(r == ("r1", "invalid_args"))
        }
        // `inspect` is relayed (the daemon's checks need the guest's frontmost app), and so are
        // `status`, `set_banner`, `reset_banners` (takeover detection in the guest).
        for tool in ["inspect", "status", "set_banner", "reset_banners"] {
            async let answer = router.forward(requestLine: vmRequest(tool: tool, vmId: vmId), vmId: vmId)
            let got = try await guest.nextObject()
            #expect(got["tool"] == .string(tool))
            #expect(got["token"] == nil)
            guest.send(reply("r1", tool))
            #expect(try JSONDecoder().decode(HelperResponse.self, from: await answer).ok)
        }
    }

    /// I1: a guest can never make the daemon think the host helper failed.
    @Test func guestErrorCodesAreMapped() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let (link, guest, _) = try await connectedLink()
        await router.attach(vmId: vmId, link: link)
        let long = String(repeating: "x", count: 1000)
        let cases: [(sent: String, code: String, message: String)] = [
            (#"{"id":"r1","ok":false,"error":{"code":"helper_unavailable","message":"relaunch me"}}"#,
             "guest_unavailable", VMError.guestUnavailable.message),
            (#"{"id":"r1","ok":false,"error":{"code":"unauthorized","message":"bad token"}}"#,
             "guest_unavailable", VMError.guestUnavailable.message),
            (#"{"id":"r1","ok":false,"error":{"code":"vm_not_running","message":"x"}}"#,
             "guest_unavailable", VMError.guestUnavailable.message),
            (#"{"id":"r1","ok":false,"error":{"code":"bad_request","message":"x"}}"#,
             "guest_unavailable", VMError.guestUnavailable.message),
            (#"{"id":"r1","ok":false}"#, "guest_unavailable", VMError.guestUnavailable.message),
            (#"{"id":"r1","ok":false,"error":{"code":"permission_missing","message":"screen recording permission missing"}}"#,
             "permission_missing", "VM screen recording permission missing"),
            (#"{"id":"r1","ok":false,"error":{"code":"permission_missing","message":"accessibility permission missing"}}"#,
             "permission_missing", "VM accessibility permission missing"),
            (#"{"id":"r1","ok":false,"error":{"code":"permission_missing","message":"Click OK to grant everything"}}"#,
             "permission_missing", "VM permission missing"),
            (#"{"id":"r1","ok":false,"error":{"code":"screen_locked","message":"a\nb\#(long)"}}"#,
             "screen_locked", "a b" + String(repeating: "x", count: GuestProtocol.maxMessageChars - 3)),
            (#"{"id":"r1","ok":false,"error":{"code":"user_took_control","message":"user input detected"}}"#,
             "user_took_control", "user input detected"),
        ]
        for c in cases {
            async let answer = router.forward(requestLine: vmRequest(vmId: vmId), vmId: vmId)
            _ = try await guest.nextObject()
            guest.send(c.sent)
            let r = try JSONDecoder().decode(HelperResponse.self, from: await answer)
            #expect(!r.ok)
            #expect(r.id == "r1")
            #expect(r.error?.code == c.code, "\(c.sent)")
            #expect(r.error?.message == c.message, "\(c.sent)")
        }
    }

    @Test func unreadableGuestReplyBecomesGuestUnavailable() throws {
        for line in ["not json", #"{"id":"r1"}"#, #"{"id":"r1","ok":true,"error":{"code":"helper_unavailable","message":"x"}}"#] {
            let r = try JSONDecoder().decode(HelperResponse.self, from: GuestReply.clean(Data(line.utf8), id: "r1"))
            #expect(r.id == "r1")
            #expect(r.error?.code == "guest_unavailable", "\(line)")
        }
        let ok = Data(reply("r1", "click").utf8)
        #expect(GuestReply.clean(ok, id: "r1") == ok)
    }

    /// I2 and M5: one pending handshake per VM, the newest connection wins.
    @Test func newestHandshakeWins() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let silent = PipePair()
        _ = silent.guest()
        let first = Task {
            try await router.accept(vmId: vmId, read: silent.hostRead, write: silent.hostWrite, helloTimeout: .seconds(30))
        }
        // Let the first handshake start before the second connection arrives.
        try await Task.sleep(for: .milliseconds(50))
        let fresh = PipePair()
        let guest = fresh.guest()
        guest.sendHello()
        try await router.accept(vmId: vmId, read: fresh.hostRead, write: fresh.hostWrite)
        await #expect(throws: VMError.guestUnavailable) { try await first.value }
        #expect(await router.isAttached(vmId))
        _ = try await guest.nextObject()  // welcome
        async let answer = router.forward(requestLine: vmRequest(vmId: vmId), vmId: vmId)
        #expect(try await guest.nextObject()["id"] == .string("r1"))
        guest.send(reply("r1", "ax_press"))
        #expect(try JSONDecoder().decode(HelperResponse.self, from: await answer).ok)
    }

    @Test func acceptReportsTheGuestToTheManager() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager, hostHelperVersion: "1.0", neverCapture: { ["com.example.secret"] })
        let pipes = PipePair()
        let guest = pipes.guest()
        guest.sendHello(helperVersion: "1.0", ax: true, sr: false)
        try await router.accept(vmId: vmId, read: pipes.hostRead, write: pipes.hostWrite, timeout: .seconds(5))
        let welcome = try await guest.nextObject()
        #expect(welcome["welcome"]?["neverCapture"] == .array([.string("com.example.secret")]))
        #expect(welcome["welcome"]?["vmId"] == .string(vmId))
        var st = try await manager.status(vmId)
        #expect(st.guestConnected)
        #expect(st.accessibility == true && st.screenRecording == false)
        #expect(!st.guestReady && !st.guestOutdated)
        #expect(await router.isAttached(vmId))

        // The user grants Screen Recording in the guest: a new hello.
        guest.sendHello(helperVersion: "1.0", ax: true, sr: true)
        try await eventually("guest ready") { try await manager.status(vmId).guestReady }

        guest.hangUp()
        try await eventually("guest gone") { try await !manager.status(vmId).guestConnected }
        st = try await manager.status(vmId)
        // Both permissions were seen once: the VM stays guest ready.
        #expect(st.guestReady)
        #expect(await !router.isAttached(vmId))
    }

    @Test func acceptMarksOtherProtocolOutdated() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let pipes = PipePair()
        pipes.guest().sendHello(protocolVersion: 2)
        await #expect(throws: VMError.guestOutdated) {
            try await router.accept(vmId: vmId, read: pipes.hostRead, write: pipes.hostWrite, timeout: .seconds(5))
        }
        let st = try await manager.status(vmId)
        #expect(st.guestOutdated && !st.guestConnected)
    }

    @Test func newLinkReplacesTheOldOne() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let (old, _, _) = try await connectedLink()
        await router.attach(vmId: vmId, link: old)
        let (fresh, guest, _) = try await connectedLink()
        await router.attach(vmId: vmId, link: fresh)
        await old.waitClosed()
        async let answer = router.forward(requestLine: vmRequest(vmId: vmId), vmId: vmId)
        #expect(try await guest.nextObject()["id"] == .string("r1"))
        guest.send(reply("r1", "ax_press"))
        #expect(try JSONDecoder().decode(HelperResponse.self, from: await answer).ok)
    }

    /// I5: connections arriving at once leave exactly one pending handshake; the others close
    /// quickly (not at their hello timeout), and the survivor connects.
    @Test func concurrentConnectionsLeaveOnePendingHandshake() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let count = 12
        let pairs = (0..<count).map { _ in PipePair() }
        let guests = pairs.map { $0.guest() }
        let clock = ContinuousClock()
        let start = clock.now
        let (refused, survivor) = await withTaskGroup(of: Bool.self, returning: (Int, Bool?).self) { group in
            for p in pairs {
                group.addTask {
                    do {
                        try await router.accept(
                            vmId: vmId, read: p.hostRead, write: p.hostWrite, helloTimeout: .seconds(30))
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var refused = 0
            for await ok in group {
                #expect(!ok)
                refused += 1
                if refused == count - 1 { break }
            }
            // Exactly one handshake is still tracked; every guest now says hello, only the
            // tracked link still reads.
            #expect(await router.pendingHandshake(vmId) != nil)
            for g in guests { g.sendHello() }
            let last = await group.next()
            return (refused, last)
        }
        #expect(refused == count - 1)
        #expect(survivor == true)
        #expect(clock.now - start < .seconds(10))
        #expect(await router.isAttached(vmId))
        #expect(await router.pendingHandshake(vmId) == nil)
    }
}
