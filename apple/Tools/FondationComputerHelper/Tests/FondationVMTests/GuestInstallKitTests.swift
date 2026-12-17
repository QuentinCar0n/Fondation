import ComputerHelperCore
import Foundation
import Testing

@testable import FondationVM

/// A fake `FondationComputerHelper.app` holding one file with `content`.
func fakeHelperApp(in root: URL, content: String) throws -> URL {
    let app = root.appendingPathComponent("src/FondationComputerHelper.app", isDirectory: true)
    let macos = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
    try Data(content.utf8).write(to: macos.appendingPathComponent("FondationComputerHelper"))
    return app
}

struct GuestInstallKitTests {
    @Test func prepareShareWritesKit() throws {
        let root = try tempRoot()
        let dir = root.appendingPathComponent("vm_a", isDirectory: true)
        let helper = try fakeHelperApp(in: root, content: "v1")
        let share = try GuestInstallKit.prepareShare(vmId: "vm_a", dir: dir, helperApp: helper)
        #expect(share == dir.appendingPathComponent("share", isDirectory: true))

        let kit = share.appendingPathComponent("Fondation", isDirectory: true)
        let binary = kit.appendingPathComponent("FondationComputerHelper.app/Contents/MacOS/FondationComputerHelper")
        #expect(try String(contentsOf: binary, encoding: .utf8) == "v1")

        let marker = try JSONDecoder().decode(
            JSONValue.self, from: Data(contentsOf: kit.appendingPathComponent("guest.json")))
        #expect(marker == .object(["vmId": .string("vm_a"), "port": .int(7100)]))

        let script = kit.appendingPathComponent("Install Fondation Guest.command")
        let mode = try #require(
            try FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o111 != 0)
        #expect(mode.intValue & 0o777 == 0o755)
        let text = try String(contentsOf: script, encoding: .utf8)
        #expect(text.hasPrefix("#!/bin/bash\n"))
        #expect(text == GuestInstallKit.command)
        #expect(text.hasSuffix("open /Applications/FondationComputerHelper.app --args guest-setup\n"))

        // Second start after the helper changed: the copy is replaced, never merged.
        try FileManager.default.removeItem(at: helper)
        let newHelper = try fakeHelperApp(in: root, content: "v2")
        try Data("old".utf8).write(
            to: kit.appendingPathComponent("FondationComputerHelper.app/Contents/stale.txt"))
        _ = try GuestInstallKit.prepareShare(vmId: "vm_a", dir: dir, helperApp: newHelper)
        #expect(try String(contentsOf: binary, encoding: .utf8) == "v2")
        #expect(
            !FileManager.default.fileExists(
                atPath: kit.appendingPathComponent("FondationComputerHelper.app/Contents/stale.txt").path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: kit.path).sorted()
        #expect(leftovers == ["FondationComputerHelper.app", "Install Fondation Guest.command", "guest.json"])
    }

    @Test func scriptMatchesTheBrief() {
        let expected = [
            "#!/bin/bash",
            "# Installs the Fondation guest helper in this virtual machine. Run it once from My Shared Files.",
            "set -euo pipefail",
            #"SRC="$(cd "$(dirname "$0")" && pwd)""#,
            #"ditto "$SRC/FondationComputerHelper.app" /Applications/FondationComputerHelper.app"#,
            #"mkdir -p "$HOME/Library/Application Support/FondationGuest""#,
            #"cp "$SRC/guest.json" "$HOME/Library/Application Support/FondationGuest/guest.json""#,
            "open /Applications/FondationComputerHelper.app --args guest-setup",
        ].joined(separator: "\n") + "\n"
        #expect(GuestInstallKit.command == expected)
    }

    @Test func prepareShareRefusesABareBinary() throws {
        let root = try tempRoot()
        let binary = root.appendingPathComponent("release", isDirectory: true)
        try FileManager.default.createDirectory(at: binary, withIntermediateDirectories: true)
        #expect(throws: VMError.self) {
            try GuestInstallKit.prepareShare(vmId: "vm_a", dir: root.appendingPathComponent("vm_a"), helperApp: binary)
        }
    }

    /// Carried from Task 8 (M-5): `disk.img` is sparse, never allocated up front.
    @Test func diskImageIsSparse() throws {
        let url = try tempRoot().appendingPathComponent("disk.img")
        try Data("old".utf8).write(to: url)
        let size: UInt64 = 64 << 30
        try DiskImage.createSparse(at: url, bytes: size)
        var st = stat()
        #expect(stat(url.path, &st) == 0)
        #expect(UInt64(st.st_size) == size)
        #expect(Int64(st.st_blocks) * 512 < 16 << 20)
    }

    /// Carried from Task 8: a short or failed transfer is an error, never a cached image.
    @Test func shortOrFailedDownloadsAreErrors() throws {
        let url = URL(string: "https://updates.example/x.ipsw")!
        func http(_ status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        }
        #expect(throws: VMError.self) { try DownloadCheck.validate(response: http(404), expectedBytes: -1, receivedBytes: 10) }
        #expect(throws: VMError.self) { try DownloadCheck.validate(response: http(500), expectedBytes: 10, receivedBytes: 10) }
        #expect(throws: VMError.self) { try DownloadCheck.validate(response: http(200), expectedBytes: 100, receivedBytes: 99) }
        #expect(throws: VMError.self) { try DownloadCheck.validate(response: http(200), expectedBytes: -1, receivedBytes: 0) }
        try DownloadCheck.validate(response: http(200), expectedBytes: 100, receivedBytes: 100)
        try DownloadCheck.validate(response: http(206), expectedBytes: -1, receivedBytes: 5)
    }

    /// Carried from Task 8: the daemon's `VmHost` keys (`maxCpu`, not `maxCPU`).
    @Test func hostJSONUsesDaemonKeys() throws {
        let limits = HostLimits(isSupported: true, maxCPU: 6, maxMemoryBytes: 12 << 30)
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(limits))
        #expect(encoded == .object(["supported": .bool(true), "maxCpu": .int(6), "maxMemoryBytes": .int(12 << 30)]))
        #expect(try JSONDecoder().decode(HostLimits.self, from: JSONEncoder().encode(limits)) == limits)

        let host = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(VMHostInfo(limits)))
        #expect(
            host
                == .object([
                    "supported": .bool(true), "maxCpu": .int(6), "maxMemoryBytes": .int(12 << 30),
                    "defaultCpu": .int(4), "defaultMemoryBytes": .int(8 << 30), "defaultDiskBytes": .int(80 << 30),
                    "minDiskBytes": .int(64 << 30),
                ]))

        // A small Mac: defaults never above its limits; an unsupported one says why.
        let small = VMHostInfo(HostLimits(isSupported: true, maxCPU: 2, maxMemoryBytes: 6 << 30))
        #expect(small.defaultCpu == 2 && small.defaultMemoryBytes == 6 << 30)
        let intel = VMHostInfo(HostLimits(isSupported: false, maxCPU: 0, maxMemoryBytes: 0))
        #expect(intel.reason == HostLimits.unsupportedReason)
    }

    /// Carried from Task 9: the connection object (owner of the fd) lives as long as the link
    /// uses the handle, and goes away once the link is closed.
    @Test func guestConnectionLivesWithItsLink() async throws {
        final class Owner {
            let fd: Int32
            init(fd: Int32) { self.fd = fd }
            deinit { Darwin.close(fd) }
        }
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        weak var weakOwner: Owner?
        var link: GuestLink? = nil
        do {
            let owner = Owner(fd: fds[0])
            weakOwner = owner
            let handle = GuestConnection.handle(fileDescriptor: fds[0], owner: owner)
            link = GuestLink(read: handle, write: handle)
        }
        let guest = FakeGuest(
            read: FileHandle(fileDescriptor: fds[1], closeOnDealloc: false),
            write: FileHandle(fileDescriptor: fds[1], closeOnDealloc: false))
        guest.sendHello()
        _ = try await link?.handshake(vmId: "vm_a", neverCapture: [], hostHelperVersion: "1.0")
        _ = try await guest.nextObject()
        #expect(weakOwner != nil)
        #expect(await link?.isConnected == true)

        await link?.close()
        link = nil
        try await eventually("connection released") { weakOwner == nil }
        // The host end is closed for real: the guest reads end of file.
        #expect(await guest.inbox.next() == nil)
        Darwin.close(fds[1])
    }
}
