import ComputerHelperCore
import Foundation
import Synchronization
import Testing

@testable import FondationVM

/// A `VMControl` over the fake backend, recording `vm_show`.
final class Shown: Sendable {
    let names = Mutex<[String]>([])
}

struct ControlRig {
    let backend = FakeBackend()
    let manager: VMManager
    let router: VMRouter
    let control: VMControl
    let shown = Shown()

    init() throws {
        manager = VMManager(root: try tempRoot(), backend: backend)
        router = VMRouter(manager: manager)
        let shown = self.shown
        control = VMControl(manager: manager, router: router, show: { _, title in shown.names.withLock { $0.append(title) } })
    }

    func call(_ tool: String, _ args: JSONValue = .emptyObject) async -> HelperResponse {
        await control.handle(id: "c1", tool: tool, args: args)
    }

    func ok(_ tool: String, _ args: JSONValue = .emptyObject) async throws -> JSONValue {
        let r = await call(tool, args)
        #expect(r.id == "c1")
        #expect(r.ok, "\(tool): \(String(describing: r.error))")
        return try #require(r.result)
    }

    func code(_ tool: String, _ args: JSONValue = .emptyObject) async -> String? {
        let r = await call(tool, args)
        #expect(r.id == "c1")
        #expect(!r.ok)
        return r.error?.code
    }
}

func vmArgs(_ id: String, _ more: [String: JSONValue] = [:]) -> JSONValue {
    .object(more.merging(["vmId": .string(id)]) { a, _ in a })
}

let createArgs = JSONValue.object([
    "name": .string("Bot VM"), "cpuCount": .int(4), "memoryBytes": .int(8 << 30), "diskBytes": .int(80 << 30),
])

struct VMControlTests {
    @Test func hostReportsLimitsAndDefaults() async throws {
        let rig = try ControlRig()
        let host = try await rig.ok("vm_host")
        #expect(host["supported"] == .bool(true))
        #expect(host["maxCpu"] == .int(8))
        #expect(host["maxMemoryBytes"] == .int(16 << 30))
        #expect(host["defaultCpu"] == .int(4))
        #expect(host["defaultDiskBytes"] == .int(80 << 30))
        #expect(host["minDiskBytes"] == .int(64 << 30))
    }

    @Test func createListStatusUpdateDelete() async throws {
        let rig = try ControlRig()
        let created = try await rig.ok("vm_create", createArgs)
        let id = try #require(created["id"]?.stringValue)
        #expect(created["state"] == .string("created"))
        #expect(created["cpuCount"] == .int(4))
        #expect(created["guestConnected"] == .bool(false))

        guard case .array(let list) = try await rig.ok("vm_list") else { Issue.record("not an array"); return }
        #expect(list.count == 1)
        #expect(try await rig.ok("vm_status", vmArgs(id))["name"] == .string("Bot VM"))

        let updated = try await rig.ok("vm_update", vmArgs(id, ["name": .string("Renamed"), "cpuCount": .int(2)]))
        #expect(updated["name"] == .string("Renamed"))
        #expect(updated["cpuCount"] == .int(2))
        #expect(updated["memoryBytes"] == .int(8 << 30))

        #expect(try await rig.ok("vm_delete", vmArgs(id)) == .emptyObject)
        #expect(await rig.code("vm_status", vmArgs(id)) == "vm_not_found")
    }

    @Test func errorsCarryVMCodes() async throws {
        let rig = try ControlRig()
        #expect(await rig.code("vm_status") == "invalid_args")
        #expect(await rig.code("vm_status", vmArgs("vm_nope")) == "vm_not_found")
        #expect(await rig.code("vm_create", .object(["name": .string("x")])) == "invalid_args")
        var tooBig = createArgs
        if case .object(var o) = tooBig { o["cpuCount"] = .int(64); tooBig = .object(o) }
        #expect(await rig.code("vm_create", tooBig) == "invalid_args")
        let id = try #require(try await rig.ok("vm_create", createArgs)["id"]?.stringValue)
        #expect(await rig.code("vm_start", vmArgs(id)) == "vm_not_ready")
        #expect(await rig.code("vm_install", vmArgs(id)) == "invalid_args")
        #expect(await rig.code("vm_install", vmArgs(id, ["image": .object(["kind": .string("usb")])])) == "invalid_args")
        #expect(await rig.code("vm_stop", vmArgs(id)) == "vm_not_running")
        #expect(await rig.code("vm_show", vmArgs(id)) == "vm_not_running")
        #expect(await rig.code("vm_reboot", vmArgs(id)) == "invalid_args")
    }

    @Test func installThenStartListensOncePerRun() async throws {
        let rig = try ControlRig()
        let id = try #require(try await rig.ok("vm_create", createArgs)["id"]?.stringValue)
        let installing = try await rig.ok("vm_install", vmArgs(id, ["image": .object(["kind": .string("latest")])]))
        #expect(["downloading", "installing", "stopped"].contains(installing["state"]?.stringValue ?? ""))
        try await eventually("installed") { try await rig.manager.status(id).state == .stopped }

        let started = try await rig.ok("vm_start", vmArgs(id))
        #expect(started["state"] == .string("running"))
        let first = try #require(rig.backend.get(\.handles).first)
        #expect(first.listens.withLock { $0 } == [GuestProtocol.port])
        // Starting a running VM again: same run, no second listener.
        _ = try await rig.ok("vm_start", vmArgs(id))
        #expect(first.listens.withLock { $0 } == [GuestProtocol.port])

        _ = try await rig.ok("vm_show", vmArgs(id))
        #expect(rig.shown.names.withLock { $0 } == ["Bot VM"])

        #expect(try await rig.ok("vm_stop", vmArgs(id))["state"] == .string("stopped"))
        _ = try await rig.ok("vm_start", vmArgs(id))
        let handles = rig.backend.get(\.handles)
        #expect(handles.count == 2)
        #expect(handles[1].listens.withLock { $0 } == [GuestProtocol.port])

        // The VM shuts down by itself (no `vm_stop`): the next run still gets its listener.
        handles[1].fireStop(nil)
        try await eventually("stopped by itself") { try await rig.manager.status(id).state == .stopped }
        _ = try await rig.ok("vm_start", vmArgs(id))
        let third = try #require(rig.backend.get(\.handles).last)
        #expect(rig.backend.get(\.handles).count == 3)
        #expect(third.listens.withLock { $0 } == [GuestProtocol.port])
    }

    /// The acceptor given to the VM handle runs the handshake and attaches the guest.
    @Test func guestConnectionOnTheListenerAttaches() async throws {
        let rig = try ControlRig()
        let id = try await installedVM(rig.manager)
        _ = try await rig.ok("vm_start", vmArgs(id))
        let handle = try #require(rig.backend.get(\.handles).first)
        let accept = try #require(handle.acceptor.withLock { $0 })
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { Darwin.close(fds[1]) }
        accept(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true))
        let guest = FakeGuest(
            read: FileHandle(fileDescriptor: fds[1], closeOnDealloc: false),
            write: FileHandle(fileDescriptor: fds[1], closeOnDealloc: false))
        guest.sendHello()
        #expect(try await guest.nextObject()["welcome"] != nil)
        try await eventually("guest attached") { await rig.router.isAttached(id) }
        #expect(try await rig.ok("vm_status", vmArgs(id))["guestConnected"] == .bool(true))

        // `vm_stop` drops the link.
        _ = try await rig.ok("vm_stop", vmArgs(id))
        try await eventually("link closed") { await !rig.router.isAttached(id) }
    }

    /// Carried from Task 9: a `never_capture` change reaches connected guests at once.
    @Test func neverCaptureChangesArePushedToGuests() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let list = Mutex(["com.example.secret"])
        let router = VMRouter(manager: manager, neverCapture: { list.withLock { $0 } })
        let (link, guest, _) = try await connectedLink()
        await router.attach(vmId: vmId, link: link)

        list.withLock { $0 = ["com.example.secret", "com.example.vault"] }
        await router.pushNeverCapture()
        let got = try await guest.nextObject()
        #expect(got["tool"] == .string("never_capture"))
        #expect(got["token"] == nil)
        #expect(got["args"] == .object(["bundleIds": .array([.string("com.example.secret"), .string("com.example.vault")])]))
        let id = try #require(got["id"]?.stringValue)
        guest.send(#"{"id":"\#(id)","ok":true}"#)
        // The link stays usable.
        async let answer = router.forward(requestLine: vmRequest(vmId: vmId), vmId: vmId)
        #expect(try await guest.nextObject()["id"] == .string("r1"))
        guest.send(reply("r1", "ax_press"))
        #expect(try JSONDecoder().decode(HelperResponse.self, from: await answer).ok)
    }
}
