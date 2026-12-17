import Foundation
import Synchronization
import Testing

@testable import ComputerHelperCore

/// A request line for VM `vmId` (P4), as the daemon writes it.
func vmRequestLine(_ tool: String, _ args: String = "{}", token: String? = testToken, vmId: String = "vm_a")
    -> String
{
    let tokenPart = token.map { #""token":"\#($0)","# } ?? ""
    return #"{"id":"r1",\#(tokenPart)"tool":"\#(tool)","args":\#(args),"workspace":{"kind":"vm","vmId":"\#(vmId)"}}"#
}

/// Records what reaches the VM relay and answers with `reply`.
final class FakeVMRelay: Sendable {
    let seen = Mutex<[(line: String, vmId: String)]>([])
    let reply: @Sendable (String) -> String

    init(reply: @escaping @Sendable (String) -> String = { _ in #"{"id":"r1","ok":true,"result":{"from":"guest"}}"# }) {
        self.reply = reply
    }

    var count: Int { seen.withLock { $0.count } }

    var forward: RequestRouter.VMForward {
        { line, vmId in
            let text = String(decoding: line, as: UTF8.self)
            self.seen.withLock { $0.append((text, vmId)) }
            return Data(self.reply(text).utf8)
        }
    }
}

func vmRouter(_ relay: FakeVMRelay?, state: HelperState = HelperState(), backend: FakeBackend = FakeBackend())
    -> RequestRouter
{
    RequestRouter(
        backend: backend, state: state, auth: .token({ testToken }),
        extra: { tool, _, _ in tool == "imessage_poll" ? .ok(.object(["local": .bool(true)])) : nil },
        vmForward: relay?.forward)
}

struct VMDispatchTests {
    @Test func vmToolGoesToTheRelayAfterTheToken() async throws {
        let relay = FakeVMRelay()
        let backend = FakeBackend()
        let router = vmRouter(relay, backend: backend)
        let bad = try decodeResponse(await router.handle(line: vmRequestLine("click", token: "nope")))
        #expect(bad.error?.code == "unauthorized")
        #expect(relay.count == 0)

        let r = try decodeResponse(await router.handle(line: vmRequestLine("click", #"{"x":3,"y":4}"#)))
        #expect(r.ok)
        #expect(r.result == .object(["from": .string("guest")]))
        #expect(relay.seen.withLock { $0.first?.vmId } == "vm_a")
        #expect(backend.callNames.isEmpty)
    }

    @Test func globalStopRefusesVMActionsButNotReads() async throws {
        let relay = FakeVMRelay()
        let state = HelperState()
        let router = vmRouter(relay, state: state)
        await state.setStopped(true)
        let click = try decodeResponse(await router.handle(line: vmRequestLine("click")))
        #expect(click.error?.code == "stopped")
        #expect(relay.count == 0)
        #expect(try decodeResponse(await router.handle(line: vmRequestLine("screenshot"))).ok)
        #expect(try decodeResponse(await router.handle(line: vmRequestLine("inspect", #"{"tool":"click","args":{}}"#))).ok)
        #expect(relay.count == 2)

        // A pending Stop of the banner refuses actions too.
        await state.setStopped(false)
        await state.requestStop()
        #expect(try decodeResponse(await router.handle(line: vmRequestLine("type"))).error?.code == "stopped")
        #expect(relay.count == 2)
    }

    @Test func controlAndExtraRequestsAreNeverRelayed() async throws {
        let relay = FakeVMRelay()
        let state = HelperState()
        let router = vmRouter(relay, state: state)
        let banner = try decodeResponse(
            await router.handle(line: vmRequestLine("set_banner", #"{"state":"running","botName":"Ada"}"#)))
        #expect(banner.ok)
        #expect(await state.banner?.botName == "Ada")
        #expect(try decodeResponse(await router.handle(line: vmRequestLine("status"))).ok)
        #expect(try decodeResponse(await router.handle(line: vmRequestLine("set_stopped", #"{"stopped":false}"#))).ok)
        let poll = try decodeResponse(await router.handle(line: vmRequestLine("imessage_poll")))
        #expect(poll.result == .object(["local": .bool(true)]))
        let send = try decodeResponse(await router.handle(line: vmRequestLine("imessage_send")))
        #expect(send.error?.message == "unknown tool")
        let register = try decodeResponse(await router.handle(line: vmRequestLine("app_register_child", #"{"pid":4242}"#)))
        #expect(register.error?.message == "app_only")
        #expect(relay.count == 0)
    }

    @Test func helperWithoutVMsAnswersVmNotFound() async throws {
        let router = vmRouter(nil)
        let r = try decodeResponse(await router.handle(line: vmRequestLine("screenshot")))
        #expect(r.id == "r1")
        #expect(r.error == HelperErrorBody(rawCode: "vm_not_found", message: "No such virtual machine."))
    }

    @Test func guestReplyIsCleanedAndKeepsTheRequestId() async throws {
        let relay = FakeVMRelay { _ in
            #"{"id":"other","ok":false,"error":{"code":"vm_not_running","message":"The virtual machine is not running."},"evil":"x"}"#
        }
        let line = await vmRouter(relay).handle(line: vmRequestLine("click"))
        let r = try decodeResponse(line)
        #expect(r.id == "r1")
        #expect(r.error?.code == "vm_not_running")
        #expect(!line.contains("evil"))

        let broken = FakeVMRelay { _ in "not json" }
        let b = try decodeResponse(await vmRouter(broken).handle(line: vmRequestLine("click")))
        #expect(b.id == "r1")
        #expect(b.error?.code == "guest_unavailable")
    }

    @Test func sessionWorkspaceStaysLocal() async throws {
        let relay = FakeVMRelay()
        let backend = FakeBackend()
        let r = try decodeResponse(await vmRouter(relay, backend: backend).handle(line: requestLine("app_list")))
        #expect(r.ok)
        #expect(relay.count == 0)
        #expect(backend.callNames == ["app_list"])
    }

    @Test func vmRelayedNames() {
        #expect(HelperTools.vmRelayed == Set(HelperTools.all).union(["inspect"]))
        #expect(!HelperTools.vmRelayed.contains(HelperTools.setBanner))
    }

    @Test func launchModeGuest() {
        let args = ["/x/FondationComputerHelper"]
        #expect(HelperLaunch.mode(arguments: args, parentPid: 4242, guest: true) == .guest)
        #expect(HelperLaunch.mode(arguments: args, parentPid: 4242, guest: false) == .socket)
        #expect(HelperLaunch.mode(arguments: args + ["--stdio"], parentPid: 4242, guest: true) == .stdio)
        #expect(HelperLaunch.mode(arguments: args + ["--stdio"], parentPid: 1, guest: true) == .guest)
        let auth = HelperLaunch.auth(for: .guest, tokenPath: "/nonexistent")
        #expect(auth.accepts(nil) && auth.accepts(""))
        #expect(!auth.accepts(testToken))
    }
}
