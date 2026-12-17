import Foundation
import Testing

@testable import FondationVM

struct VMManagerTests {
    @Test func createWritesConfig() async throws {
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: FakeBackend())
        let status = try await manager.create(validSpec)
        #expect(status.id.hasPrefix("vm_"))
        #expect(status.id.count == 3 + 32)
        #expect(status.state == .created)
        #expect(!status.installed)
        let file = root.appendingPathComponent(status.id).appendingPathComponent("config.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(json["id"] as? String == status.id)
        #expect(json["state"] as? String == "created")
        #expect(await manager.list().map(\.id) == [status.id])
    }

    @Test func createRejectsOutOfBoundsSpec() async throws {
        let manager = VMManager(root: try tempRoot(), backend: FakeBackend())
        var cpu = validSpec
        cpu.cpuCount = 1
        var tooManyCPU = validSpec
        tooManyCPU.cpuCount = 9
        var memory = validSpec
        memory.memoryBytes = 17 << 30
        var lowMemory = validSpec
        lowMemory.memoryBytes = 2 << 30
        var disk = validSpec
        disk.diskBytes = 32 << 30
        var name = validSpec
        name.name = "  "
        for spec in [cpu, tooManyCPU, memory, lowMemory, disk, name] {
            await #expect {
                _ = try await manager.create(spec)
            } throws: { ($0 as? VMError)?.code == "invalid_args" }
        }
        #expect(await manager.list().isEmpty)
    }

    @Test func createRefusedOnUnsupportedHost() async throws {
        let backend = FakeBackend()
        backend.set {
            $0.limits = HostLimits(
                isSupported: false, reason: HostLimits.unsupportedReason, maxCPU: 8, maxMemoryBytes: 16 << 30)
        }
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: backend)
        await #expect(throws: VMError.unsupportedHost) { _ = try await manager.create(validSpec) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func installGoesThroughDownloadAndInstall() async throws {
        let backend = FakeBackend()
        let download = Gate()
        let install = Gate()
        backend.set {
            $0.downloadGate = download
            $0.installGate = install
        }
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: backend)
        let id = try await manager.create(validSpec).id
        try await manager.install(id, image: .latest)

        try await eventually("download at 0.5") {
            let s = try await manager.status(id)
            return s.state == .downloading && s.phase == "download" && s.progress == 0.5
        }
        let part = root.appendingPathComponent("ipsw-cache/24A335.ipsw.part")
        #expect(FileManager.default.fileExists(atPath: part.path))
        // A second install while one runs is refused.
        await #expect(throws: VMError.busy) { try await manager.install(id, image: .latest) }
        await download.open()

        try await eventually("installing") {
            let s = try await manager.status(id)
            return s.state == .installing && s.phase == "install"
        }
        #expect(!FileManager.default.fileExists(atPath: part.path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("ipsw-cache/24A335.ipsw").path))
        await install.open()

        try await eventually("stopped") { try await manager.status(id).state == .stopped }
        let s = try await manager.status(id)
        #expect(s.installed)
        #expect(s.ipswBuild == "24A335")
        #expect(s.phase == nil && s.progress == nil && s.error == nil)
        // An installed VM is not installed again.
        await #expect(throws: VMError.notReady) { try await manager.install(id, image: .latest) }
        // The platform identity was stored.
        let reloaded = VMManager(root: root, backend: backend)
        #expect(try await reloaded.status(id).installed)
        let config = try JSONSerialization.jsonObject(
            with: Data(contentsOf: root.appendingPathComponent("\(id)/config.json"))) as? [String: Any]
        #expect(config?["machineIdentifier"] as? String == Data([9, 9]).base64EncodedString())
        #expect(config?["hardwareModel"] as? String == Data([1, 2, 3]).base64EncodedString())
    }

    @Test func installBelowImageMinimumFails() async throws {
        let backend = FakeBackend()
        backend.set { $0.image.minCPU = 6 }
        let manager = VMManager(root: try tempRoot(), backend: backend)
        let id = try await manager.create(validSpec).id
        try await manager.install(id, image: .latest)
        try await eventually("failed") { try await manager.status(id).state == .failed }
        let s = try await manager.status(id)
        #expect(!(s.error ?? "").isEmpty)
        #expect(!s.installed)
        #expect(backend.get(\.installs) == 0)
    }

    @Test func installFailureIsRetryable() async throws {
        let backend = FakeBackend()
        backend.set { $0.downloadError = POSIXError(.ENOSPC) }
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: backend)
        let id = try await manager.create(validSpec).id
        try await manager.install(id, image: .latest)
        try await eventually("failed") { try await manager.status(id).state == .failed }
        let failed = try await manager.status(id)
        #expect(failed.error == "Not enough disk space.")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("ipsw-cache/24A335.ipsw.part").path))

        // The install step itself fails once, then works.
        backend.set {
            $0.downloadError = nil
            $0.installErrors = [POSIXError(.ENOSPC)]
        }
        try await manager.install(id, image: .latest)
        try await eventually("failed again") {
            let s = try await manager.status(id)
            return s.state == .failed && backend.get(\.installs) == 1
        }
        try await manager.install(id, image: .latest)
        try await eventually("stopped") { try await manager.status(id).state == .stopped }
        let s = try await manager.status(id)
        #expect(s.installed && s.error == nil)
        // The image downloaded by the second try is reused by the third.
        #expect(backend.get(\.downloads) == 2)
    }

    @Test func installFromFileSkipsDownload() async throws {
        let backend = FakeBackend()
        let manager = VMManager(root: try tempRoot(), backend: backend)
        let id = try await manager.create(validSpec).id
        await #expect {
            try await manager.install(id, image: .file(path: "relative.ipsw"))
        } throws: { ($0 as? VMError)?.code == "invalid_args" }
        try await manager.install(id, image: .file(path: "/tmp/UniversalMac.ipsw"))
        try await eventually("stopped") { try await manager.status(id).state == .stopped }
        #expect(backend.get(\.downloads) == 0)
        #expect(try await manager.status(id).installed)
    }

    @Test func thirdStartHitsLimit() async throws {
        let backend = FakeBackend()
        let manager = VMManager(root: try tempRoot(), backend: backend)
        let a = try await installedVM(manager, name: "A")
        let b = try await installedVM(manager, name: "B")
        let c = try await installedVM(manager, name: "C")
        #expect(try await manager.start(a).state == .running)
        #expect(try await manager.start(b).state == .running)
        await #expect(throws: VMError.limit) { _ = try await manager.start(c) }
        #expect(backend.get(\.starts) == 2)
        #expect(try await manager.status(c).state == .stopped)
        #expect(try await manager.stop(a).state == .stopped)
        #expect(try await manager.start(c).state == .running)
        #expect(backend.get(\.starts) == 3)
        // Each start refreshed the shared folder.
        #expect(backend.get(\.shares).allSatisfy { $0.lastPathComponent == "share" })
    }

    @Test func backendLimitErrorMapsToVmLimit() async throws {
        let backend = FakeBackend()
        let manager = VMManager(root: try tempRoot(), backend: backend)
        let id = try await installedVM(manager)
        backend.set { $0.startError = VMError.limit }
        await #expect {
            _ = try await manager.start(id)
        } throws: { ($0 as? VMError)?.code == "vm_limit" }
        let s = try await manager.status(id)
        #expect(s.state == .stopped)
        #expect(await manager.handle(id) == nil)
    }

    @Test func startRequiresInstalled() async throws {
        let backend = FakeBackend()
        let manager = VMManager(root: try tempRoot(), backend: backend)
        let id = try await manager.create(validSpec).id
        await #expect(throws: VMError.notReady) { _ = try await manager.start(id) }
        await #expect(throws: VMError.notFound) { _ = try await manager.start("vm_nope") }
        await #expect(throws: VMError.notRunning) { _ = try await manager.stop(id) }
        #expect(backend.get(\.starts) == 0)
    }

    @Test func deleteRunningIsBusy() async throws {
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: FakeBackend())
        let id = try await installedVM(manager)
        _ = try await manager.start(id)
        #expect(await manager.handle(id) != nil)
        await #expect(throws: VMError.busy) { try await manager.delete(id) }
        _ = try await manager.stop(id)
        try await manager.delete(id)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(id).path))
        await #expect(throws: VMError.notFound) { _ = try await manager.status(id) }
    }

    @Test func guestShutdownMarksStopped() async throws {
        let backend = FakeBackend()
        let manager = VMManager(root: try tempRoot(), backend: backend)
        let id = try await installedVM(manager)
        _ = try await manager.start(id)
        await manager.setGuest(id, connected: true, accessibility: true, screenRecording: true, outdated: false)
        let up = try await manager.status(id)
        #expect(up.guestConnected && up.guestReady)
        let handle = try #require(backend.get(\.handles).first)
        handle.fireStop(nil)
        try await eventually("stopped") { try await manager.status(id).state == .stopped }
        let s = try await manager.status(id)
        #expect(!s.guestConnected)
        #expect(s.guestReady)  // set up once, stays known
        #expect(await manager.handle(id) == nil)

        // A crash marks it failed with the message; it can start again.
        _ = try await manager.start(id)
        try #require(backend.get(\.handles).last).fireStop(POSIXError(.EIO))
        try await eventually("failed") { try await manager.status(id).state == .failed }
        #expect(!(try await manager.status(id).error ?? "").isEmpty)
        #expect(try await manager.start(id).state == .running)
        // A late stop from the first run does not touch the current one.
        handle.fireStop(nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await manager.status(id).state == .running)
    }

    @Test func staleStatesAreResetOnLoad() async throws {
        let root = try tempRoot()
        let backend = FakeBackend()
        let first = VMManager(root: root, backend: backend)
        let running = try await installedVM(first, name: "Running")
        let installing = try await first.create(validSpec).id

        func rewrite(_ id: String, state: String) throws {
            let url = root.appendingPathComponent("\(id)/config.json")
            var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            json["state"] = state
            try JSONSerialization.data(withJSONObject: json).write(to: url)
        }
        let starting = try await installedVM(first, name: "Starting")
        let stopping = try await installedVM(first, name: "Stopping")
        let downloading = try await first.create(validSpec).id
        try rewrite(running, state: "running")
        try rewrite(installing, state: "installing")
        try rewrite(starting, state: "starting")
        try rewrite(stopping, state: "stopping")
        try rewrite(downloading, state: "downloading")
        let part = root.appendingPathComponent("ipsw-cache/25B1.ipsw.part")
        try Data("x".utf8).write(to: part)

        let manager = VMManager(root: root, backend: backend)
        for id in [running, starting, stopping] {
            #expect(try await manager.status(id).state == .stopped)
            #expect(try await manager.status(id).installed)
        }
        let d = try await manager.status(downloading)
        #expect(d.state == .failed && d.error == "interrupted" && !d.installed)
        let s = try await manager.status(installing)
        #expect(s.state == .failed)
        #expect(s.error == "interrupted")
        #expect(!FileManager.default.fileExists(atPath: part.path))
        // The reset was written back, and the interrupted install starts again.
        let again = VMManager(root: root, backend: backend)
        #expect(try await again.status(installing).state == .failed)
        try await again.install(installing, image: .latest)
        try await eventually("reinstalled") { try await again.status(installing).state == .stopped }
    }

    @Test func concurrentInstallsShareOneDownload() async throws {
        let backend = FakeBackend()
        let gate = Gate()
        backend.set { $0.downloadGate = gate }
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: backend)
        let a = try await manager.create(validSpec).id
        let b = try await manager.create(validSpec).id
        try await manager.install(a, image: .latest)
        try await manager.install(b, image: .latest)
        try await eventually("both downloading at 0.5") {
            let sa = try await manager.status(a)
            let sb = try await manager.status(b)
            return sa.state == .downloading && sb.state == .downloading && sa.progress == 0.5 && sb.progress == 0.5
        }
        await gate.open()
        try await eventually("both stopped") {
            let sa = try await manager.status(a)
            let sb = try await manager.status(b)
            return sa.state == .stopped && sb.state == .stopped
        }
        #expect(try await manager.status(a).installed)
        #expect(try await manager.status(b).installed)
        #expect(backend.get(\.downloads) == 1)
        #expect(backend.get(\.installs) == 2)
        let cache = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("ipsw-cache").path)
        #expect(cache == ["24A335.ipsw"])
        let image = try String(contentsOf: root.appendingPathComponent("ipsw-cache/24A335.ipsw"), encoding: .utf8)
        #expect(image == "ipsw")
    }

    @Test func failedSharedDownloadFailsEveryWaiter() async throws {
        let backend = FakeBackend()
        let gate = Gate()
        backend.set {
            $0.downloadGate = gate
            $0.downloadError = POSIXError(.EIO)
        }
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: backend)
        let a = try await manager.create(validSpec).id
        let b = try await manager.create(validSpec).id
        try await manager.install(a, image: .latest)
        try await manager.install(b, image: .latest)
        try await eventually("both downloading") {
            let sa = try await manager.status(a).state
            let sb = try await manager.status(b).state
            return sa == .downloading && sb == .downloading
        }
        await gate.open()
        try await eventually("both failed") {
            let sa = try await manager.status(a).state
            let sb = try await manager.status(b).state
            return sa == .failed && sb == .failed
        }
        let cache = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("ipsw-cache").path)
        #expect(cache.isEmpty)
        let error = try await manager.status(a).error ?? ""
        #expect(error == "A file operation failed (Input/output error).")
        #expect(backend.get(\.downloads) == 1)
    }

    @Test func busyWhileStartingOrDownloading() async throws {
        let backend = FakeBackend()
        let startGate = Gate()
        let downloadGate = Gate()
        let manager = VMManager(root: try tempRoot(), backend: backend)
        let id = try await installedVM(manager)
        backend.set {
            $0.startGate = startGate
            $0.downloadGate = downloadGate
        }

        let first = Task { try await manager.start(id) }
        try await eventually("starting") { try await manager.status(id).state == .starting }
        await #expect(throws: VMError.busy) { _ = try await manager.start(id) }
        await #expect(throws: VMError.busy) { _ = try await manager.stop(id) }
        await #expect(throws: VMError.busy) { try await manager.delete(id) }
        await #expect(throws: VMError.busy) { _ = try await manager.update(id, name: "X", cpuCount: nil, memoryBytes: nil) }
        await startGate.open()
        #expect(try await first.value.state == .running)
        #expect(backend.get(\.starts) == 1)

        // A fresh root: the image is not cached, so the install downloads it.
        let fresh = VMManager(root: try tempRoot(), backend: backend)
        let dl = try await fresh.create(validSpec).id
        try await fresh.install(dl, image: .latest)
        try await eventually("downloading") { try await fresh.status(dl).state == .downloading }
        await #expect(throws: VMError.notRunning) { _ = try await fresh.stop(dl) }
        await #expect(throws: VMError.busy) { try await fresh.delete(dl) }
        await #expect(throws: VMError.busy) { _ = try await fresh.update(dl, name: "X", cpuCount: nil, memoryBytes: nil) }
        await #expect(throws: VMError.notReady) { _ = try await fresh.start(dl) }
        await downloadGate.open()
        try await eventually("stopped") { try await fresh.status(dl).state == .stopped }
    }

    @Test func traversalIdsAreNotFound() async throws {
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: FakeBackend())
        _ = try await manager.create(validSpec)
        let bad = ["../x", "..", "vm_" + String(repeating: "z", count: 32), "vm_../../etc", "/tmp", ""]
        for id in bad {
            await #expect(throws: VMError.notFound) { _ = try await manager.status(id) }
            await #expect(throws: VMError.notFound) { try await manager.delete(id) }
            await #expect(throws: VMError.notFound) { _ = try await manager.start(id) }
            await #expect(throws: VMError.notFound) { try await manager.install(id, image: .latest) }
            #expect(!VMStorage.isValidID(id))
        }
        // A folder with a bad name next to the VMs is never loaded.
        let rogue = root.appendingPathComponent("vm_" + String(repeating: "z", count: 32))
        try FileManager.default.createDirectory(at: rogue, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: rogue.appendingPathComponent("config.json"))
        #expect(await VMManager(root: root, backend: FakeBackend()).list().count == 1)
    }

    @Test func vmStoppingByItselfDuringStop() async throws {
        let backend = FakeBackend()
        let manager = VMManager(root: try tempRoot(), backend: backend)
        let id = try await installedVM(manager)
        _ = try await manager.start(id)
        let handle = try #require(backend.get(\.handles).first)
        handle.firesOnStopDuringStop.withLock { $0 = true }
        let s = try await manager.stop(id)
        #expect(s.state == .stopped && s.error == nil)
        #expect(await manager.handle(id) == nil)
        #expect(handle.stopCount == 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(try await manager.status(id).state == .stopped)
        #expect(try await manager.start(id).state == .running)
    }

    @Test func updateKeepsImageMinimums() async throws {
        let backend = FakeBackend()
        backend.set {
            $0.image.minCPU = 3
            $0.image.minMemoryBytes = 6 << 30
        }
        let root = try tempRoot()
        let manager = VMManager(root: root, backend: backend)
        let id = try await installedVM(manager)
        await #expect {
            _ = try await manager.update(id, name: nil, cpuCount: 2, memoryBytes: nil)
        } throws: { ($0 as? VMError)?.code == "invalid_args" }
        await #expect {
            _ = try await manager.update(id, name: nil, cpuCount: nil, memoryBytes: 4 << 30)
        } throws: { ($0 as? VMError)?.code == "invalid_args" }
        #expect(try await manager.update(id, name: nil, cpuCount: 3, memoryBytes: 6 << 30).cpuCount == 3)
        // Still checked after a reload.
        let again = VMManager(root: root, backend: backend)
        await #expect {
            _ = try await again.update(id, name: nil, cpuCount: 2, memoryBytes: nil)
        } throws: { ($0 as? VMError)?.code == "invalid_args" }
    }

    @Test func fileErrorsDoNotLeakPaths() {
        let move = NSError(
            domain: NSCocoaErrorDomain, code: NSFileWriteFileExistsError,
            userInfo: [NSFilePathErrorKey: "/Users/x/Library/Application Support/Fondation/vms/ipsw-cache/24A335.ipsw"])
        #expect(!errorText(move).contains("ipsw"))
        let full = NSError(
            domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        #expect(errorText(full) == "Not enough disk space.")
        #expect(errorText(POSIXError(.ENOSPC)) == "Not enough disk space.")
        #expect(errorText(VMError.failed("x")) == "x")
    }

    @Test func updateWhileRunningIsBusy() async throws {
        let manager = VMManager(root: try tempRoot(), backend: FakeBackend())
        let id = try await installedVM(manager)
        _ = try await manager.start(id)
        await #expect(throws: VMError.busy) {
            _ = try await manager.update(id, name: "New", cpuCount: nil, memoryBytes: nil)
        }
        _ = try await manager.stop(id)
        let s = try await manager.update(id, name: " New ", cpuCount: 6, memoryBytes: nil)
        #expect(s.name == "New" && s.cpuCount == 6 && s.memoryBytes == 8 << 30)
        await #expect {
            _ = try await manager.update(id, name: nil, cpuCount: 1, memoryBytes: nil)
        } throws: { ($0 as? VMError)?.code == "invalid_args" }
        #expect(try await manager.status(id).cpuCount == 6)
    }

    @Test func statusJSONUsesDaemonKeys() throws {
        let status = VMStatus(
            id: "vm_1", name: "A", state: .running, phase: nil, progress: nil, cpuCount: 4,
            memoryBytes: 8 << 30, diskBytes: 80 << 30, ipswBuild: "24A335", installed: true,
            guestConnected: true, guestReady: true, guestOutdated: false, accessibility: true,
            screenRecording: false, error: nil)
        let json = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any])
        #expect(json["state"] as? String == "running")
        #expect(json["cpuCount"] as? Int == 4)
        #expect(json["memoryBytes"] as? UInt64 == 8 << 30)
        #expect(json["diskBytes"] as? UInt64 == 80 << 30)
        #expect(json["guestConnected"] as? Bool == true)
        #expect(json["guestReady"] as? Bool == true)
        #expect(json["guestOutdated"] as? Bool == false)
        #expect(json["screenRecording"] as? Bool == false)
        #expect(json["ipswBuild"] as? String == "24A335")
        #expect(json["phase"] == nil && json["error"] == nil)
        #expect(Set(json.keys).isSubset(of: [
            "id", "name", "state", "phase", "progress", "cpuCount", "memoryBytes", "diskBytes", "ipswBuild",
            "installed", "guestConnected", "guestReady", "guestOutdated", "accessibility", "screenRecording",
            "error",
        ]))
    }

    @Test func wireShapesOfSpecAndImage() throws {
        let latest = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ImageSource.latest)) as? [String: String]
        #expect(latest == ["kind": "latest"])
        let file = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(ImageSource.file(path: "/a.ipsw"))) as? [String: String]
        #expect(file == ["kind": "file", "path": "/a.ipsw"])
        #expect(try JSONDecoder().decode(ImageSource.self, from: Data(#"{"kind":"latest"}"#.utf8)) == .latest)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ImageSource.self, from: Data(#"{"kind":"web"}"#.utf8))
        }
        let spec = try JSONDecoder().decode(
            VMSpec.self,
            from: Data(#"{"name":"A","cpuCount":4,"memoryBytes":8589934592,"diskBytes":85899345920}"#.utf8))
        #expect(spec == validSpec.with(name: "A"))
        #expect(VMError.limit.code == "vm_limit" && VMError.failed("x").code == "error")
    }
}

extension VMSpec {
    func with(name: String) -> VMSpec {
        var s = self
        s.name = name
        return s
    }
}
