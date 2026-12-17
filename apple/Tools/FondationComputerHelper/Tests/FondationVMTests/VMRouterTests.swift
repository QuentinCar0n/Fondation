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
        for tool in ["set_banner", "set_stopped", "status", "never_capture", "imessage_poll", "imessage_send", "app_register_child"] {
            let r = try errorCode(await router.forward(requestLine: vmRequest(tool: tool, vmId: vmId), vmId: vmId))
            #expect(r == ("r1", "invalid_args"))
        }
        // `inspect` is relayed (the daemon's checks need the guest's frontmost app).
        async let answer = router.forward(requestLine: vmRequest(tool: "inspect", vmId: vmId), vmId: vmId)
        let got = try await guest.nextObject()
        #expect(got["tool"] == .string("inspect"))
        guest.send(reply("r1", "inspect"))
        _ = await answer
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
}
