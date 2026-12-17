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
        var inputMonitoring: Bool?
        var outdated = false

        /// Accessibility and Screen Recording granted, and Input Monitoring not refused (an
        /// older guest helper does not report it).
        var ready: Bool { accessibility == true && screenRecording == true && inputMonitoring != false }
    }

    private let storage: VMStorage
    private let backend: any VirtualizationBackend
    private let prepareShare: SharePreparer
    private var configs: [String: VMConfig]
    private var progress: [String: Double] = [:]
    private var handles: [String: any VMHandle] = [:]
    private var guests: [String: GuestInfo] = [:]
    /// One download per cache file: concurrent installs of the same build await the same task.
    private var downloads: [URL: Task<Void, any Error>] = [:]
    /// VMs validating or installing from each cached image (a bad image is removed only once
    /// no other VM uses it).
    private var imageUsers: [URL: Set<String>] = [:]
    /// VMs waiting on each download, for their progress.
    private var downloadWaiters: [URL: Set<String>] = [:]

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
        guard spec.diskBytes >= VMDefaults.minDiskBytes, spec.diskBytes <= VMDefaults.maxDiskBytes else {
            throw VMError.invalidArgs(
                "The disk must be between \(gib(VMDefaults.minDiskBytes)) and \(gib(VMDefaults.maxDiskBytes)) GB.")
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
            try Self.checkImageMinimums(
                cpu: cpuCount ?? c.spec.cpuCount, memory: memoryBytes ?? c.spec.memoryBytes,
                minCPU: c.imageMinCPU ?? 0, minMemory: c.imageMinMemoryBytes ?? 0)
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
        // The cached image this install uses. It is removed only when the image itself is bad
        // (it does not load, or the installer says it is unreadable or invalid), so a retry
        // downloads it again instead of failing the same way forever; never while another VM
        // installs from it.
        var cached: URL?
        var badImage = false
        defer { if let cached { imageUsers[cached]?.remove(id) } }
        do {
            let ipsw: URL
            let info: RestoreImageInfo
            switch image {
            case .latest:
                info = try await backend.latestRestoreImage()
                try checkMinimums(id, info)
                let file = storage.cachedImage(build: info.build)
                if !FileManager.default.fileExists(atPath: file.path) {
                    try await download(info.url, to: file, for: id)
                }
                cached = file
                imageUsers[file, default: []].insert(id)
                // The file must load as a restore image (a full-length but corrupt file).
                do {
                    _ = try await backend.restoreImage(at: file)
                } catch {
                    badImage = true
                    throw error
                }
                ipsw = file
            case .file(let path):
                ipsw = URL(fileURLWithPath: path)
                info = try await backend.restoreImage(at: ipsw)
                try checkMinimums(id, info)
            }

            var c = try config(id)
            let dir = storage.dir(id)
            c.ipswBuild = info.build
            c.hardwareModel = info.hardwareModel
            c.imageMinCPU = info.minCPU
            c.imageMinMemoryBytes = info.minMemoryBytes
            c.machineIdentifier = try backend.preparePlatform(dir: dir, image: info, diskBytes: c.spec.diskBytes)
            c.state = .installing
            try save(c)
            progress[id] = 0
            VMStorage.log.notice("vm_install_started")

            do {
                try await backend.install(config: c, dir: dir, ipsw: ipsw) { [weak self] value in
                    Task { await self?.setProgress(id, phase: .installing, value) }
                }
            } catch {
                badImage = Self.isBadImageError(error)
                throw error
            }
            c = try config(id)
            c.state = .stopped
            c.installed = true
            c.error = nil
            progress[id] = nil
            commit(c)
            VMStorage.log.notice("vm_installed")
        } catch {
            progress[id] = nil
            if badImage, let cached {
                imageUsers[cached]?.remove(id)
                if imageUsers[cached]?.isEmpty ?? true {
                    try? FileManager.default.removeItem(at: cached)
                    VMStorage.log.notice("vm_cached_image_removed")
                } else {
                    VMStorage.log.notice("vm_cached_image_kept_in_use")
                }
            }
            guard var c = configs[id] else { return }  // deleted meanwhile
            c.state = .failed
            c.error = errorText(error)
            commit(c)
            VMStorage.log.error("vm_install_failed")
        }
    }

    /// The installer found the image unreadable or invalid (`VZErrorDomain` 10004
    /// `restoreImageLoadFailed`, 10005 `invalidRestoreImage`). Any other failure keeps the cache.
    private static func isBadImageError(_ error: any Error) -> Bool {
        let ns = error as NSError
        return ns.domain == vzErrorDomain && (ns.code == 10004 || ns.code == 10005)
    }

    /// Downloads `url` into the cache file `cached`, once for all the installs that want it.
    /// The image is written to `<cached>.part` and renamed only once the download succeeded;
    /// on failure the `.part` is removed.
    private func download(_ url: URL, to cached: URL, for id: String) async throws {
        downloadWaiters[cached, default: []].insert(id)
        defer { downloadWaiters[cached]?.remove(id) }
        let task: Task<Void, any Error>
        if let running = downloads[cached] {
            task = running
        } else {
            let part = storage.partFile(for: cached)
            let cacheDir = storage.cacheDir
            let backend = self.backend
            task = Task {
                defer { self.downloads[cached] = nil }
                let fm = FileManager.default
                do {
                    try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                    try? fm.removeItem(at: part)
                    try await backend.download(url, to: part) { value in
                        Task { await self.setDownloadProgress(cached, value) }
                    }
                    try fm.moveItem(at: part, to: cached)
                } catch {
                    try? fm.removeItem(at: part)
                    throw error
                }
            }
            downloads[cached] = task
        }
        try await task.value
    }

    private func setDownloadProgress(_ cached: URL, _ value: Double) {
        for id in downloadWaiters[cached] ?? [] {
            setProgress(id, phase: .downloading, value)
        }
    }

    private func checkMinimums(_ id: String, _ info: RestoreImageInfo) throws {
        let c = try config(id)
        do {
            try Self.checkImageMinimums(
                cpu: c.spec.cpuCount, memory: c.spec.memoryBytes, minCPU: info.minCPU,
                minMemory: info.minMemoryBytes)
        } catch let e as VMError {
            throw VMError.failed(e.message)
        }
    }

    private static func checkImageMinimums(cpu: Int, memory: UInt64, minCPU: Int, minMemory: UInt64) throws {
        if cpu < minCPU || memory < minMemory {
            throw VMError.invalidArgs(
                "This macOS image needs at least \(minCPU) CPUs and \(gib(minMemory)) GB of memory.")
        }
    }

    private func setProgress(_ id: String, phase: VMState, _ value: Double) {
        // A late update from the previous phase, or an older one of this phase, is dropped.
        guard configs[id]?.state == phase else { return }
        let value = min(max(value, 0), 1)
        if let current = progress[id], value < current { return }
        progress[id] = value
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
        // A stopping VM still holds its hypervisor slot.
        let active = configs.values.filter { [.starting, .running, .stopping].contains($0.state) }.count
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
            commit(now)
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
        commit(c)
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
                commit(now)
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
        commit(c)
        VMStorage.log.notice("vm_stopped")
    }

    // MARK: Guest

    /// What the guest link reports (Task 9). The permissions granted while connected (`GuestInfo.ready`)
    /// mark the VM `guestReady` for good.
    public func setGuest(
        _ id: String, connected: Bool, accessibility: Bool?, screenRecording: Bool?, inputMonitoring: Bool? = nil,
        outdated: Bool
    ) {
        guard var c = configs[id] else { return }
        var g = guests[id] ?? GuestInfo()
        g.connected = connected
        if let accessibility { g.accessibility = accessibility }
        if let screenRecording { g.screenRecording = screenRecording }
        if let inputMonitoring { g.inputMonitoring = inputMonitoring }
        g.outdated = outdated
        guests[id] = g
        if connected, g.ready, !c.guestReady {
            c.guestReady = true
            commit(c)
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

    /// Final transitions: memory always follows, the file write is best effort (a stale file
    /// is fixed by the reset on load), so a full disk never leaves a VM `busy` until restart.
    private func commit(_ c: VMConfig) {
        configs[c.id] = c
        do {
            try storage.save(c)
        } catch {
            VMStorage.log.error("vm_config_write_failed")
        }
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
            guestReady: g.connected ? g.ready : c.guestReady,
            guestOutdated: g.outdated, accessibility: g.accessibility, screenRecording: g.screenRecording,
            inputMonitoring: g.inputMonitoring, error: c.error)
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
