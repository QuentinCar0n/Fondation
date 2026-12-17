import ComputerHelperCore
import Foundation
import Synchronization
import Testing
import Virtualization

@testable import FondationVM

/// A guest connected through `router.accept` on pipes, its welcome read.
func acceptedGuest(_ router: VMRouter, vmId: String, hello: String) async throws -> FakeGuest {
    let pipes = PipePair()
    let guest = pipes.guest()
    guest.send(hello)
    try await router.accept(
        vmId: vmId, read: pipes.hostRead, write: pipes.hostWrite, helloUpdateInterval: .milliseconds(10))
    #expect(try await guest.nextObject()["welcome"] != nil)
    return guest
}

func helloLine(ax: Bool = true, sr: Bool = true, im: Bool?) -> String {
    let imPart = im.map { #","inputMonitoring":\#($0)"# } ?? ""
    return #"{"hello":{"protocolVersion":1,"helperVersion":"","accessibility":\#(ax),"screenRecording":\#(sr)\#(imPart)}}"#
}

/// A TCP port that accepts connections and never answers.
func silentServer() throws -> (fd: Int32, port: UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
    }
    #expect(bound == 0)
    #expect(listen(fd, 4) == 0)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    return (fd, UInt16(bigEndian: addr.sin_port))
}

struct ReviewFixTests {
    // MARK: I1, Input Monitoring

    /// A guest helper that predates the field: the two-permission rule, no key in the status.
    @Test func helloWithoutInputMonitoringKeepsTwoPermissionRule() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let guest = try await acceptedGuest(router, vmId: vmId, hello: helloLine(im: nil))
        let status = try await manager.status(vmId)
        #expect(status.guestConnected && status.guestReady)
        #expect(status.inputMonitoring == nil)
        let json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(status))
        #expect(json["inputMonitoring"] == nil)
        _ = guest
    }

    @Test func inputMonitoringFalseIsNotReadyUntilGranted() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let router = VMRouter(manager: manager)
        let control = VMControl(manager: manager, router: router, show: { _, _ in })
        let guest = try await acceptedGuest(router, vmId: vmId, hello: helloLine(im: false))
        let before = try #require(await control.handle(id: "s", tool: "vm_status", args: vmArgs(vmId)).result)
        #expect(before["guestReady"] == .bool(false))
        #expect(before["inputMonitoring"] == .bool(false))
        #expect(before["guestConnected"] == .bool(true))

        guest.send(helloLine(im: true))
        try await eventually("granted") { try await manager.status(vmId).guestReady }
        let after = try await manager.status(vmId)
        #expect(after.inputMonitoring == true)
    }

    @Test func helloAndStatusWithoutTheKeyRoundTrip() throws {
        let hello = try JSONDecoder().decode(
            GuestHello.self,
            from: Data(#"{"protocolVersion":1,"helperVersion":"1.0","accessibility":true,"screenRecording":false}"#.utf8))
        #expect(hello.inputMonitoring == nil)
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(hello))
        #expect(encoded["inputMonitoring"] == nil)
        #expect(try JSONDecoder().decode(GuestHello.self, from: JSONEncoder().encode(hello)) == hello)
        let withIM = GuestHello(
            protocolVersion: 1, helperVersion: "1.0", accessibility: true, screenRecording: true, inputMonitoring: false)
        #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(withIM))["inputMonitoring"] == .bool(false))

        let statusJSON = #"{"id":"vm_a","name":"A","state":"running","cpuCount":4,"memoryBytes":1,"diskBytes":1,"installed":true,"guestConnected":true,"guestReady":true,"guestOutdated":false}"#
        let status = try JSONDecoder().decode(VMStatus.self, from: Data(statusJSON.utf8))
        #expect(status.inputMonitoring == nil)
        #expect(try JSONDecoder().decode(VMStatus.self, from: JSONEncoder().encode(status)) == status)
    }

    // MARK: I2, VZ error texts

    @Test func vzErrorsNeverShowSystemText() {
        #expect(vzErrorDomain == VZErrorDomain)
        for code in [1, 2, 3, 4, 5, 7, 8, 9, 10, 11, 10001, 10004, 10006, 10007, 20001, 99] {
            let error = NSError(
                domain: VZErrorDomain, code: code,
                userInfo: [NSLocalizedDescriptionKey: "/Users/x/Library/Application Support/Fondation/vms/vm_a/disk.img"])
            let text = errorText(error)
            #expect(!text.contains("/"), "code \(code): \(text)")
            #expect(!text.contains("Users"))
        }
        #expect(errorText(NSError(domain: VZErrorDomain, code: 8)) == "Not enough disk space.")
        #expect(errorText(NSError(domain: VZErrorDomain, code: 5)) == "The virtual machine's disk image is unreadable.")
        #expect(errorText(NSError(domain: VZErrorDomain, code: 42)) == "The virtual machine failed (code 42).")
        #expect(VZBackend.mapStartError(NSError(domain: VZErrorDomain, code: 6)) as? VMError == .limit)
    }

    // MARK: M1, ordered never_capture pushes

    @Test func neverCapturePushesEndOnTheNewestList() async throws {
        let (manager, vmId) = try await managerWithVM(running: true)
        let list = Mutex(["a"])
        let router = VMRouter(manager: manager, neverCapture: { list.withLock { $0 } })
        let (link, guest, _) = try await connectedLink()
        await router.attach(vmId: vmId, link: link)

        for next in [["a", "1"], ["a", "2"], ["a", "3"]] {
            list.withLock { $0 = next }
            await router.pushNeverCapture()
        }
        // Each push waits for the previous reply, so the guest sees them in order and ends on "3".
        var seen: [String] = []
        while seen.last != "3" {
            let got = try await guest.nextObject()
            guard case .array(let ids)? = got["args"]?["bundleIds"], let last = ids.last?.stringValue else {
                Issue.record("not a never_capture push")
                return
            }
            seen.append(last)
            guest.send(#"{"id":"\#(got["id"]?.stringValue ?? "")","ok":true}"#)
        }
        #expect(seen == seen.sorted())
        #expect(Set(seen).count == seen.count)
    }

    // MARK: M2, download cancellation

    @Test(.timeLimit(.minutes(1))) func cancelledDownloadReturns() async throws {
        let server = try silentServer()
        defer { Darwin.close(server.fd) }
        let file = try tempRoot().appendingPathComponent("x.ipsw.part")
        let url = URL(string: "http://127.0.0.1:\(server.port)/x.ipsw")!
        // Cancelled before it starts, and cancelled while it waits on a silent server.
        let early = Task { try await Downloader.download(url, to: file, progress: { _ in }) }
        early.cancel()
        await #expect(throws: CancellationError.self) { try await early.value }

        let late = Task { try await Downloader.download(url, to: file, progress: { _ in }) }
        try await Task.sleep(for: .milliseconds(200))
        late.cancel()
        await #expect(throws: CancellationError.self) { try await late.value }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: M3 and N1, a bad cached image is removed, and only a bad one

    @Test func onlyABadImageRemovesTheCache() async throws {
        let backend = FakeBackend()
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: backend)
        let cache = root.appendingPathComponent("ipsw-cache/24A335.ipsw")
        let id = try await manager.create(validSpec).id

        // A failure that says nothing about the image keeps it.
        for error: any Error in [
            NSError(domain: VZErrorDomain, code: 10007), NSError(domain: VZErrorDomain, code: 1),
            POSIXError(.ENOSPC), VMError.failed("x"),
        ] {
            backend.set { $0.installErrors = [error] }
            try await manager.install(id, image: .latest)
            try await eventually("install failed") { try await manager.status(id).state == .failed }
            #expect(FileManager.default.fileExists(atPath: cache.path), "\(error)")
        }
        #expect(backend.get(\.downloads) == 1)

        // The installer says the image is unreadable or invalid: removed.
        for code in [10004, 10005] {
            backend.set { $0.installErrors = [NSError(domain: VZErrorDomain, code: code)] }
            try await manager.install(id, image: .latest)
            try await eventually("install failed") { try await manager.status(id).state == .failed }
            #expect(!FileManager.default.fileExists(atPath: cache.path))
        }
        #expect(backend.get(\.downloads) == 2)

        // The cached file does not load as an image: removed.
        backend.set { $0.restoreImageError = NSError(domain: VZErrorDomain, code: 10005) }
        try await manager.install(id, image: .latest)
        try await eventually("validation failed") { try await manager.status(id).state == .failed }
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        #expect(backend.get(\.downloads) == 3)

        // The retry downloads it again and installs.
        backend.set { $0.restoreImageError = nil }
        try await manager.install(id, image: .latest)
        try await eventually("installed") { try await manager.status(id).state == .stopped }
        #expect(backend.get(\.downloads) == 4)
        #expect(FileManager.default.fileExists(atPath: cache.path))
    }

    /// A bad-image verdict never removes a file another VM is installing from.
    @Test func cachedImageInUseIsKept() async throws {
        let backend = FakeBackend()
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: backend)
        let cache = root.appendingPathComponent("ipsw-cache/24A335.ipsw")
        let gate = Gate()
        backend.set { $0.installGate = gate }
        let a = try await manager.create(validSpec).id
        var specB = validSpec
        specB.name = "Other VM"
        let b = try await manager.create(specB).id

        try await manager.install(a, image: .latest)
        try await eventually("A installing") { backend.get(\.installs) == 1 }

        backend.set { $0.restoreImageError = NSError(domain: VZErrorDomain, code: 10005) }
        try await manager.install(b, image: .latest)
        try await eventually("B failed") { try await manager.status(b).state == .failed }
        #expect(FileManager.default.fileExists(atPath: cache.path))

        await gate.open()
        try await eventually("A installed") { try await manager.status(a).state == .stopped }
        #expect(FileManager.default.fileExists(atPath: cache.path))

        // Nobody uses it any more: the next bad verdict removes it.
        try await manager.install(b, image: .latest)
        try await eventually("B failed again") { try await manager.status(b).state == .failed }
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }
}
