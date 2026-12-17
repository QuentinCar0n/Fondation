import Foundation
import Synchronization
import Testing

@testable import FondationVM

/// Suspends callers until opened. Opening before `wait` lets it pass at once.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let w = waiters
        waiters = []
        for c in w { c.resume() }
    }
}

final class FakeHandle: VMHandle {
    private let onStop = Mutex<(@Sendable ((any Error)?) -> Void)?>(nil)
    private let stops = Mutex(0)
    /// The VM also reports that it stopped by itself while `stop` runs.
    let firesOnStopDuringStop = Mutex(false)

    var stopCount: Int { stops.withLock { $0 } }

    func stop() async throws {
        stops.withLock { $0 += 1 }
        if firesOnStopDuringStop.withLock({ $0 }) {
            fireStop(nil)
            try await Task.sleep(for: .milliseconds(30))  // lets the manager handle it first
        }
    }

    func setOnStop(_ f: @escaping @Sendable ((any Error)?) -> Void) { onStop.withLock { $0 = f } }

    /// Ports `listen` was called with, and the last acceptor.
    let listens = Mutex<[UInt32]>([])
    let acceptor = Mutex<(@Sendable (FileHandle) -> Void)?>(nil)

    func listen(port: UInt32, accept: @escaping @Sendable (FileHandle) -> Void) {
        listens.withLock { $0.append(port) }
        acceptor.withLock { $0 = accept }
    }

    /// The VM stops by itself (guest shutdown or crash).
    func fireStop(_ error: (any Error)?) { onStop.withLock { $0 }?(error) }
}

/// Settable stand-in for Virtualization.framework.
final class FakeBackend: VirtualizationBackend {
    struct State {
        var limits = HostLimits(isSupported: true, maxCPU: 8, maxMemoryBytes: 16 << 30)
        var image = RestoreImageInfo(
            url: URL(string: "https://updates.example/UniversalMac_24A335_Restore.ipsw")!,
            build: "24A335", minCPU: 2, minMemoryBytes: 4 << 30, hardwareModel: Data([1, 2, 3]))
        var downloadError: (any Error)?
        /// Thrown by `restoreImage(at:)` (a corrupt cached image).
        var restoreImageError: (any Error)?
        var installErrors: [any Error] = []
        var startError: (any Error)?
        var startGate: Gate?
        var downloadGate: Gate?
        var installGate: Gate?
        var downloads = 0
        var installs = 0
        var starts = 0
        var shares: [URL] = []
        var handles: [FakeHandle] = []
    }

    let state = Mutex(State())

    func set(_ f: (inout State) -> Void) { state.withLock { f(&$0) } }
    func get<T>(_ f: (State) -> T) -> T { state.withLock { f($0) } }

    func hostLimits() -> HostLimits { get(\.limits) }

    func latestRestoreImage() async throws -> RestoreImageInfo { get(\.image) }

    func restoreImage(at file: URL) async throws -> RestoreImageInfo {
        if let e = get(\.restoreImageError) { throw e }
        var i = get(\.image)
        i.url = file
        return i
    }

    func download(_ url: URL, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let (gate, error) = state.withLock { s -> (Gate?, (any Error)?) in
            s.downloads += 1
            return (s.downloadGate, s.downloadError)
        }
        try Data("partial".utf8).write(to: file)
        progress(0.5)
        await gate?.wait()
        if let error { throw error }
        try Data("ipsw".utf8).write(to: file)
        progress(1)
    }

    func preparePlatform(dir: URL, image: RestoreImageInfo, diskBytes: UInt64) throws -> Data {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent("aux.img"))
        try Data().write(to: dir.appendingPathComponent("disk.img"))
        return Data([9, 9])
    }

    func install(config: VMConfig, dir: URL, ipsw: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let (gate, error) = state.withLock { s -> (Gate?, (any Error)?) in
            s.installs += 1
            return (s.installGate, s.installErrors.isEmpty ? nil : s.installErrors.removeFirst())
        }
        progress(0.25)
        await gate?.wait()
        if let error { throw error }
        progress(1)
    }

    func start(config: VMConfig, dir: URL, share: URL) async throws -> any VMHandle {
        await get(\.startGate)?.wait()
        return try state.withLock { s in
            s.starts += 1
            s.shares.append(share)
            if let e = s.startError { throw e }
            let h = FakeHandle()
            s.handles.append(h)
            return h
        }
    }
}

// MARK: Test support

let validSpec = VMSpec(name: "Bot VM", cpuCount: 4, memoryBytes: 8 << 30, diskBytes: 80 << 30)

func tempRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("fondation-vm-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Polls until `condition` holds, or fails the test after `timeout`.
func eventually(
    _ what: String, timeout: Duration = .seconds(5), sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("timed out waiting for \(what)", sourceLocation: sourceLocation)
    throw CancellationError()
}

/// Creates and installs a VM through the fake backend.
func installedVM(_ manager: VMManager, name: String = "Bot VM") async throws -> String {
    var spec = validSpec
    spec.name = name
    let id = try await manager.create(spec).id
    try await manager.install(id, image: .latest)
    try await eventually("install of \(name)") { try await manager.status(id).state == .stopped }
    return id
}
