import Foundation

/// Life cycle of the bots' macOS VMs (SPEC, bots P4): create, install, start, stop, delete.
/// Every state change is written to `<root>/<id>/config.json` at once (atomic write), so a
/// helper that quits or crashes leaves no ghost `running` or `installing` state: on load,
/// `downloading` and `installing` become `failed` ("interrupted", install again),
/// `starting`, `running` and `stopping` become `stopped`, and `.part` downloads are removed.
public actor VMManager {
    /// At most two macOS VMs run at once on a host (kernel limit, macOS license).
    public static let maxRunning = 2

    /// Prepares the folder shared read-only with the guest at each start and returns it
    /// (`GuestInstallKit.prepareShare`, Task 10). The default only creates `<dir>/share`.
    public typealias SharePreparer = @Sendable (_ vmId: String, _ dir: URL) throws -> URL

    public static var defaultRoot: URL { VMStorage.defaultRoot }

    public static let defaultSharePreparer: SharePreparer = { _, dir in
        let share = dir.appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        return share
    }

    /// What the guest helper last told us, while its link is up. Never written to disk.
    private struct GuestInfo {
        var connected = false
        var accessibility: Bool?
        var screenRecording: Bool?
        var outdated = false
    }

    private let storage: VMStorage
    private let backend: any VirtualizationBackend
    private let prepareShare: SharePreparer
    private var configs: [String: VMConfig]
    private var progress: [String: Double] = [:]
    private var handles: [String: any VMHandle] = [:]
    private var guests: [String: GuestInfo] = [:]

    public init(
        root: URL = VMManager.defaultRoot, backend: any VirtualizationBackend,
        prepareShare: @escaping SharePreparer = VMManager.defaultSharePreparer
    ) {
        let storage = VMStorage(root: root)
        self.storage = storage
        self.backend = backend
        self.prepareShare = prepareShare
        self.configs = Self.loadResettingStaleStates(storage)
    }

    private static func loadResettingStaleStates(_ storage: VMStorage) -> [String: VMConfig] {
        storage.removePartFiles()
        var out: [String: VMConfig] = [:]
        for var c in storage.loadAll() {
            let before = c
            switch c.state {
            case .downloading, .installing:
                c.state = .failed
                c.error = "interrupted"
            case .starting, .running, .stopping:
                c.state = .stopped
            case .created, .stopped, .failed:
                break
            }
            if c != before {
                VMStorage.log.notice("vm_state_reset")
                try? storage.save(c)
            }
            out[c.id] = c
        }
        return out
    }

    // MARK: Reading

    public func host() -> HostLimits { backend.hostLimits() }

    public func list() -> [VMStatus] {
        configs.values
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            .map(makeStatus)
    }

    public func status(_ id: String) throws -> VMStatus { makeStatus(try config(id)) }

    public func handle(_ id: String) -> (any VMHandle)? { handles[id] }

    // MARK: Create, update, delete

    public func create(_ spec: VMSpec) throws -> VMStatus {
        let limits = backend.hostLimits()
        guard limits.isSupported else { throw VMError.unsupportedHost }
        var spec = spec
        spec.name = try Self.checkedName(spec.name)
        try Self.checkBounds(cpu: spec.cpuCount, memory: spec.memoryBytes, limits: limits)
        guard spec.diskBytes >= VMDefaults.minDiskBytes else {
            throw VMError.invalidArgs("The disk needs at least \(gib(VMDefaults.minDiskBytes)) GB.")
        }
        let config = VMConfig(id: VMStorage.newID(), spec: spec)
        do {
            try storage.save(config)
        } catch {
            try? storage.delete(config.id)
            throw VMError.failed(errorText(error))
        }
        configs[config.id] = config
        VMStorage.log.notice("vm_created")
        return makeStatus(config)
    }

    public func update(_ id: String, name: String?, cpuCount: Int?, memoryBytes: UInt64?) throws -> VMStatus {
        var c = try config(id)
        guard [.created, .stopped, .failed].contains(c.state) else { throw VMError.busy }
        if let name { c.spec.name = try Self.checkedName(name) }
        if cpuCount != nil || memoryBytes != nil {
            try Self.checkBounds(
                cpu: cpuCount ?? c.spec.cpuCount, memory: memoryBytes ?? c.spec.memoryBytes,
                limits: backend.hostLimits())
            if let cpuCount { c.spec.cpuCount = cpuCount }
            if let memoryBytes { c.spec.memoryBytes = memoryBytes }
        }
        try save(c)
        return makeStatus(c)
    }

    public func delete(_ id: String) throws {
        let c = try config(id)
        guard [.created, .stopped, .failed].contains(c.state), handles[id] == nil else { throw VMError.busy }
        do {
            try storage.delete(id)
        } catch {
            throw VMError.failed(errorText(error))
        }
        configs[id] = nil
        progress[id] = nil
        guests[id] = nil
        VMStorage.log.notice("vm_deleted")
    }

    // MARK: Install

    /// Starts the install in a task and returns at once; `status` follows it.
    public func install(_ id: String, image: ImageSource) throws {
        var c = try config(id)
        switch c.state {
        case .downloading, .installing: throw VMError.busy
        case .created: break
        case .failed where !c.installed: break
        default: throw VMError.notReady
        }
        if case .file(let path) = image, path.isEmpty || !path.hasPrefix("/") {
            throw VMError.invalidArgs("The image path must be absolute.")
        }
        c.state = image == .latest ? .downloading : .installing
        c.error = nil
        try save(c)
        progress[id] = 0
        Task { await self.runInstall(id, image: image) }
    }

    private func runInstall(_ id: String, image: ImageSource) async {
        var part: URL?
        do {
            let ipsw: URL
            let info: RestoreImageInfo
            switch image {
            case .latest:
                info = try await backend.latestRestoreImage()
                try checkMinimums(id, info)
                let cached = storage.cachedImage(build: info.build)
                if !FileManager.default.fileExists(atPath: cached.path) {
                    let p = storage.partFile(for: cached)
                    part = p
                    try FileManager.default.createDirectory(at: storage.cacheDir, withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: p)
                    try await backend.download(info.url, to: p) { [weak self] value in
                        Task { await self?.setProgress(id, phase: .downloading, value) }
                    }
                    try FileManager.default.moveItem(at: p, to: cached)
                    part = nil
                }
                ipsw = cached
            case .file(let path):
                ipsw = URL(fileURLWithPath: path)
                info = try await backend.restoreImage(at: ipsw)
                try checkMinimums(id, info)
            }

            var c = try config(id)
            let dir = storage.dir(id)
            c.ipswBuild = info.build
            c.hardwareModel = info.hardwareModel
            c.machineIdentifier = try backend.preparePlatform(dir: dir, image: info, diskBytes: c.spec.diskBytes)
            c.state = .installing
            try save(c)
            progress[id] = 0
            VMStorage.log.notice("vm_install_started")

            try await backend.install(config: c, dir: dir, ipsw: ipsw) { [weak self] value in
                Task { await self?.setProgress(id, phase: .installing, value) }
            }
            c = try config(id)
            c.state = .stopped
            c.installed = true
            c.error = nil
            progress[id] = nil
            try save(c)
            VMStorage.log.notice("vm_installed")
        } catch {
            if let part { try? FileManager.default.removeItem(at: part) }
            progress[id] = nil
            guard var c = configs[id] else { return }  // deleted meanwhile
            c.state = .failed
            c.error = errorText(error)
            try? save(c)
            VMStorage.log.error("vm_install_failed")
        }
    }

    private func checkMinimums(_ id: String, _ info: RestoreImageInfo) throws {
        let c = try config(id)
        if c.spec.cpuCount < info.minCPU || c.spec.memoryBytes < info.minMemoryBytes {
            throw VMError.failed(
                "This macOS image needs at least \(info.minCPU) CPUs and \(gib(info.minMemoryBytes)) GB of memory.")
        }
    }

    private func setProgress(_ id: String, phase: VMState, _ value: Double) {
        // A late update from the previous phase is dropped.
        guard configs[id]?.state == phase else { return }
        progress[id] = min(max(value, 0), 1)
    }

    // MARK: Start, stop

    public func start(_ id: String) async throws -> VMStatus {
        var c = try config(id)
        guard c.installed else { throw VMError.notReady }
        switch c.state {
        case .running: return makeStatus(c)
        case .stopped, .failed: break
        default: throw VMError.busy
        }
        let active = configs.values.filter { $0.state == .starting || $0.state == .running }.count
        guard active < Self.maxRunning else { throw VMError.limit }

        let dir = storage.dir(id)
        let share: URL
        do {
            share = try prepareShare(id, dir)
        } catch {
            throw VMError.failed(errorText(error))
        }
        c.state = .starting
        c.error = nil
        try save(c)

        let handle: any VMHandle
        do {
            handle = try await backend.start(config: c, dir: dir, share: share)
        } catch {
            guard var now = configs[id] else { throw VMError.notFound }
            if error as? VMError == .limit {
                now.state = .stopped
            } else {
                now.state = .failed
                now.error = errorText(error)
            }
            try? save(now)
            VMStorage.log.error("vm_start_failed")
            throw (error as? VMError) ?? VMError.failed(errorText(error))
        }

        handles[id] = handle
        handle.setOnStop { [weak self, weak handle] error in
            let message = error.map(errorText)
            Task { await self?.handleStopped(id, handle: handle, error: message) }
        }
        c = try config(id)
        c.state = .running
        try? save(c)
        VMStorage.log.notice("vm_started")
        return makeStatus(c)
    }

    public func stop(_ id: String) async throws -> VMStatus {
        var c = try config(id)
        switch c.state {
        case .running: break
        case .starting, .stopping: throw VMError.busy
        default: throw VMError.notRunning
        }
        guard let handle = handles[id] else {
            c.state = .stopped
            try save(c)
            return makeStatus(c)
        }
        c.state = .stopping
        try save(c)
        do {
            try await handle.stop()
        } catch {
            if var now = configs[id], now.state == .stopping {
                now.state = .running
                try? save(now)
            }
            throw VMError.failed(errorText(error))
        }
        markStopped(id, error: nil)
        return try status(id)
    }

    private func handleStopped(_ id: String, handle: (any VMHandle)?, error: String?) {
        // Only the handle of the current run may stop it.
        guard let handle, let current = handles[id], current === handle else { return }
        markStopped(id, error: error)
    }

    private func markStopped(_ id: String, error: String?) {
        handles[id] = nil
        guests[id] = nil
        guard var c = configs[id] else { return }
        c.state = error == nil ? .stopped : .failed
        c.error = error
        try? save(c)
        VMStorage.log.notice("vm_stopped")
    }

    // MARK: Guest

    /// What the guest link reports (Task 9). Both permissions granted while connected marks
    /// the VM `guestReady` for good.
    public func setGuest(_ id: String, connected: Bool, accessibility: Bool?, screenRecording: Bool?, outdated: Bool) {
        guard var c = configs[id] else { return }
        var g = guests[id] ?? GuestInfo()
        g.connected = connected
        if let accessibility { g.accessibility = accessibility }
        if let screenRecording { g.screenRecording = screenRecording }
        g.outdated = outdated
        guests[id] = g
        if connected, g.accessibility == true, g.screenRecording == true, !c.guestReady {
            c.guestReady = true
            try? save(c)
        }
    }

    // MARK: Helpers

    private func config(_ id: String) throws -> VMConfig {
        guard let c = configs[id] else { throw VMError.notFound }
        return c
    }

    private func save(_ c: VMConfig) throws {
        do {
            try storage.save(c)
        } catch {
            throw VMError.failed(errorText(error))
        }
        configs[c.id] = c
    }

    private func makeStatus(_ c: VMConfig) -> VMStatus {
        let g = guests[c.id] ?? GuestInfo()
        let phase: String? =
            switch c.state {
            case .downloading: "download"
            case .installing: "install"
            default: nil
            }
        return VMStatus(
            id: c.id, name: c.spec.name, state: c.state, phase: phase,
            progress: phase == nil ? nil : progress[c.id],
            cpuCount: c.spec.cpuCount, memoryBytes: c.spec.memoryBytes, diskBytes: c.spec.diskBytes,
            ipswBuild: c.ipswBuild, installed: c.installed, guestConnected: g.connected,
            guestReady: g.connected ? (g.accessibility == true && g.screenRecording == true) : c.guestReady,
            guestOutdated: g.outdated, accessibility: g.accessibility, screenRecording: g.screenRecording,
            error: c.error)
    }

    private static func checkedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw VMError.invalidArgs("The name is empty.") }
        guard trimmed.count <= VMDefaults.maxNameLength,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw VMError.invalidArgs("The name must be one line of at most \(VMDefaults.maxNameLength) characters.")
        }
        return trimmed
    }

    private static func checkBounds(cpu: Int, memory: UInt64, limits: HostLimits) throws {
        guard cpu >= VMDefaults.minCPU, cpu <= limits.maxCPU else {
            throw VMError.invalidArgs("The CPU count must be between \(VMDefaults.minCPU) and \(limits.maxCPU).")
        }
        guard memory >= VMDefaults.minMemoryBytes, memory <= limits.maxMemoryBytes else {
            throw VMError.invalidArgs(
                "The memory must be between \(gib(VMDefaults.minMemoryBytes)) and \(gib(limits.maxMemoryBytes)) GB.")
        }
    }
}

/// Whole GiB, for messages.
func gib(_ bytes: UInt64) -> UInt64 { bytes >> 30 }
