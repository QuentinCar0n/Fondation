import Foundation
import Synchronization
import Testing

@testable import ComputerHelperCore

/// Records the `vm_*` control requests and the `never_capture` notifications.
final class FakeVMControl: Sendable {
    let seen = Mutex<[(id: String, tool: String, args: JSONValue)]>([])
    let neverCaptureChanges = Mutex(0)

    var handler: RequestRouter.VMControlHandler {
        { id, tool, args in
            self.seen.withLock { $0.append((id, tool, args)) }
            // A wrong id from the handler is replaced by the request's.
            return tool == "vm_start"
                ? .failure(id: "other", rawCode: "vm_limit", "Two virtual machines are already running on this Mac.")
                : .success(id: "other", result: .object(["tool": .string(tool)]))
        }
    }

    var count: Int { seen.withLock { $0.count } }

    var onNeverCapture: @Sendable () async -> Void {
        { self.neverCaptureChanges.withLock { $0 += 1 } }
    }
}

func controlRouter(_ control: FakeVMControl?, auth: HelperAuth = .token({ testToken })) -> RequestRouter {
    RequestRouter(
        backend: FakeBackend(), state: HelperState(), auth: auth, vmControl: control?.handler,
        neverCaptureChanged: control?.onNeverCapture)
}

struct VMControlDispatchTests {
    @Test func vmControlNeedsTheToken() async throws {
        let control = FakeVMControl()
        let router = controlRouter(control)
        let bad = try decodeResponse(await router.handle(line: requestLine("vm_list", token: "nope")))
        #expect(bad.error?.code == "unauthorized")
        let none = try decodeResponse(await router.handle(line: requestLine("vm_list", token: nil)))
        #expect(none.error?.code == "unauthorized")
        #expect(control.count == 0)
    }

    @Test func everyVMControlRequestReachesTheHandlerUnderItsId() async throws {
        let control = FakeVMControl()
        let router = controlRouter(control)
        for tool in HelperTools.vmControl.sorted() {
            let r = try decodeResponse(await router.handle(line: requestLine(tool, #"{"vmId":"vm_a"}"#, id: "q-\(tool)")))
            #expect(r.id == "q-\(tool)")
            if tool == "vm_start" {
                #expect(r.error?.code == "vm_limit")
            } else {
                #expect(r.result == .object(["tool": .string(tool)]))
            }
        }
        #expect(control.count == 10)
        #expect(control.seen.withLock { $0.first { $0.tool == "vm_status" }?.args } == .object(["vmId": .string("vm_a")]))
    }

    /// A `vm` workspace does not send a control request to a guest.
    @Test func vmControlWithAVMWorkspaceStaysOnTheHost() async throws {
        let control = FakeVMControl()
        let relay = FakeVMRelay()
        let router = RequestRouter(
            backend: FakeBackend(), state: HelperState(), auth: .token({ testToken }), vmForward: relay.forward,
            vmControl: control.handler)
        let r = try decodeResponse(await router.handle(line: vmRequestLine("vm_status", #"{"vmId":"vm_a"}"#)))
        #expect(r.ok)
        #expect(relay.count == 0)
        #expect(control.count == 1)
    }

    /// Stdio and guest helpers have no VMs: `vm_*` is an unknown tool there.
    @Test func noVMControlMeansUnknownTool() async throws {
        let router = controlRouter(nil, auth: .stdioNoToken)
        let r = try decodeResponse(await router.handle(line: requestLine("vm_create", token: nil)))
        #expect(r.error?.code == "invalid_args")
        #expect(r.error?.message == "unknown tool")
    }

    @Test func neverCaptureNotifiesTheVMs() async throws {
        let control = FakeVMControl()
        let router = controlRouter(control)
        let r = try decodeResponse(
            await router.handle(line: requestLine("never_capture", #"{"bundleIds":["com.example.vault"]}"#)))
        #expect(r.ok)
        #expect(control.neverCaptureChanges.withLock { $0 } == 1)
        // Refused before the token check: no notification.
        _ = await router.handle(line: requestLine("never_capture", #"{"bundleIds":[]}"#, token: "nope"))
        #expect(control.neverCaptureChanges.withLock { $0 } == 1)
    }
}
