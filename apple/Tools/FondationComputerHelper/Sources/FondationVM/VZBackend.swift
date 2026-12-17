import Foundation
import Synchronization
import Virtualization
import os

// The real `VirtualizationBackend`: Virtualization.framework (P4). macOS guests exist only on
// Apple silicon (`#if arch(arm64)`); elsewhere the host reports `unsupported_host`. Every
// `VZVirtualMachine` is created and used on the main actor (its default queue).
//
// Configuration (fixed choices): `VZMacPlatformConfiguration` (hardware model, machine
// identifier, `aux.img`), `VZMacOSBootLoader`, one 1920 x 1200 display at 80 ppi, the sparse
// `disk.img` as a virtio block device, NAT network, a virtio socket device (the guest link,
// port 7100), the `share/` folder read-only through the macOS guest automount tag, Mac
// keyboard and trackpad.

public final class VZBackend: VirtualizationBackend {
    static let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "vm")

    public static let displayWidth = 1920
    public static let displayHeight = 1200
    public static let displayPPI = 80

    public init() {}

    public func hostLimits() -> HostLimits {
        #if arch(arm64)
        let supported = VZVirtualMachine.isSupported
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let maxCPU = min(VZVirtualMachineConfiguration.maximumAllowedCPUCount, max(cores - 2, 0))
        let maxMemory = min(
            VZVirtualMachineConfiguration.maximumAllowedMemorySize, ProcessInfo.processInfo.physicalMemory / 2)
        return HostLimits(
            isSupported: supported, reason: supported ? nil : HostLimits.unsupportedReason, maxCPU: maxCPU,
            maxMemoryBytes: maxMemory)
        #else
        return HostLimits(isSupported: false, reason: HostLimits.unsupportedReason, maxCPU: 0, maxMemoryBytes: 0)
        #endif
    }

    public func latestRestoreImage() async throws -> RestoreImageInfo {
        #if arch(arm64)
        return try await withCheckedThrowingContinuation { cont in
            VZMacOSRestoreImage.fetchLatestSupported { result in
                cont.resume(with: result.flatMap { Self.info(of: $0) })
            }
        }
        #else
        throw VMError.unsupportedHost
        #endif
    }

    public func restoreImage(at file: URL) async throws -> RestoreImageInfo {
        #if arch(arm64)
        return try await withCheckedThrowingContinuation { cont in
            VZMacOSRestoreImage.load(from: file) { result in
                cont.resume(with: result.flatMap { Self.info(of: $0) })
            }
        }
        #else
        throw VMError.unsupportedHost
        #endif
    }

    public func download(_ url: URL, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await Downloader.download(url, to: file, progress: progress)
    }

    public func preparePlatform(dir: URL, image: RestoreImageInfo, diskBytes: UInt64) throws -> Data {
        #if arch(arm64)
        guard let model = VZMacHardwareModel(dataRepresentation: image.hardwareModel), model.isSupported else {
            throw VMError.invalidArgs(Self.imageNotSupported)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try VZMacAuxiliaryStorage(
            creatingStorageAt: dir.appendingPathComponent("aux.img"), hardwareModel: model, options: [.allowOverwrite])
        try DiskImage.createSparse(at: dir.appendingPathComponent("disk.img"), bytes: diskBytes)
        return VZMacMachineIdentifier().dataRepresentation
        #else
        throw VMError.unsupportedHost
        #endif
    }

    public func install(
        config: VMConfig, dir: URL, ipsw: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        #if arch(arm64)
        try await Self.installOnMain(config: config, dir: dir, ipsw: ipsw, progress: progress)
        #else
        throw VMError.unsupportedHost
        #endif
    }

    public func start(config: VMConfig, dir: URL, share: URL) async throws -> any VMHandle {
        #if arch(arm64)
        return try await Self.startOnMain(config: config, dir: dir, share: share)
        #else
        throw VMError.unsupportedHost
        #endif
    }

    /// Shows the window of a running VM (`vm_show`).
    @MainActor
    public static func show(_ handle: any VMHandle, title: String) throws {
        #if arch(arm64)
        guard let handle = handle as? VZHandle else { throw VMError.notRunning }
        showVMWindow(handle.vm, title: title)
        #else
        throw VMError.unsupportedHost
        #endif
    }

    static let imageNotSupported = "This macOS image does not run on this Mac."

    /// `VZErrorDomain` code 6 (`virtualMachineLimitExceeded`, two macOS VMs already run on this
    /// host, ours or another app's) is `vm_limit`; any other error passes as is.
    static func mapStartError(_ error: any Error) -> any Error {
        let ns = error as NSError
        if ns.domain == VZErrorDomain, ns.code == 6 { return VMError.limit }
        return error
    }
}

#if arch(arm64)
extension VZBackend {
    static func info(of image: VZMacOSRestoreImage) -> Result<RestoreImageInfo, any Error> {
        guard let requirements = image.mostFeaturefulSupportedConfiguration,
            requirements.hardwareModel.isSupported
        else { return .failure(VMError.invalidArgs(imageNotSupported)) }
        return .success(
            RestoreImageInfo(
                url: image.url, build: image.buildVersion, minCPU: requirements.minimumSupportedCPUCount,
                minMemoryBytes: requirements.minimumSupportedMemorySize,
                hardwareModel: requirements.hardwareModel.dataRepresentation))
    }

    @MainActor
    static func configuration(config: VMConfig, dir: URL, share: URL?) throws -> VZVirtualMachineConfiguration {
        guard let modelData = config.hardwareModel, let model = VZMacHardwareModel(dataRepresentation: modelData),
            model.isSupported
        else { throw VMError.invalidArgs(imageNotSupported) }
        guard let idData = config.machineIdentifier,
            let identifier = VZMacMachineIdentifier(dataRepresentation: idData)
        else { throw VMError.failed("The virtual machine's identity is missing; install it again.") }

        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = model
        platform.machineIdentifier = identifier
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: dir.appendingPathComponent("aux.img"))

        let c = VZVirtualMachineConfiguration()
        c.platform = platform
        c.bootLoader = VZMacOSBootLoader()
        c.cpuCount = config.spec.cpuCount
        c.memorySize = config.spec.memoryBytes

        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [
            VZMacGraphicsDisplayConfiguration(
                widthInPixels: displayWidth, heightInPixels: displayHeight, pixelsPerInch: displayPPI)
        ]
        c.graphicsDevices = [graphics]

        let disk = try VZDiskImageStorageDeviceAttachment(
            url: dir.appendingPathComponent("disk.img"), readOnly: false)
        c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]

        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        c.networkDevices = [network]

        c.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        if let share {
            let fs = VZVirtioFileSystemDeviceConfiguration(
                tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
            fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: share, readOnly: true))
            c.directorySharingDevices = [fs]
        }

        c.keyboards = [VZMacKeyboardConfiguration()]
        c.pointingDevices = [VZMacTrackpadConfiguration()]
        try c.validate()
        return c
    }

    @MainActor
    static func installOnMain(
        config: VMConfig, dir: URL, ipsw: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let vm = VZVirtualMachine(configuration: try configuration(config: config, dir: dir, share: nil))
        let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: ipsw)
        let observation = installer.progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
            progress(p.fractionCompleted)
        }
        defer { observation.invalidate() }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            installer.install { result in cont.resume(with: result.mapError(mapStartError)) }
        }
        // The installer leaves the VM stopped; `vm` and `installer` are released here.
        withExtendedLifetime((vm, installer)) {}
    }

    @MainActor
    static func startOnMain(config: VMConfig, dir: URL, share: URL) async throws -> VZHandle {
        let vm = VZVirtualMachine(configuration: try configuration(config: config, dir: dir, share: share))
        let handle = VZHandle(vm: vm)
        vm.delegate = handle
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            vm.start { result in cont.resume(with: result.mapError(mapStartError)) }
        }
        log.notice("vz_vm_started")
        return handle
    }
}

/// A running `VZVirtualMachine`. Every use of `vm` is on the main actor (its queue).
final class VZHandle: NSObject, VMHandle, VZVirtualMachineDelegate, VZVirtioSocketListenerDelegate,
    @unchecked Sendable
{
    /// How long a stop waits for the guest to shut down before the VM is stopped by force.
    static let gracefulStopTimeout: Duration = .seconds(30)

    nonisolated(unsafe) let vm: VZVirtualMachine
    private let onStop = Mutex<(@Sendable ((any Error)?) -> Void)?>(nil)
    private let acceptors = Mutex<[UInt32: @Sendable (FileHandle) -> Void]>([:])
    /// Set while `stop` runs: the stop it causes is ours, not the VM stopping by itself.
    private let stopping = Mutex(false)
    @MainActor private var listeners: [UInt32: VZVirtioSocketListener] = [:]

    @MainActor init(vm: VZVirtualMachine) {
        self.vm = vm
    }

    func setOnStop(_ f: @escaping @Sendable ((any Error)?) -> Void) { onStop.withLock { $0 = f } }

    /// Asks the guest to shut down, waits up to `gracefulStopTimeout`, then stops by force.
    func stop() async throws {
        stopping.withLock { $0 = true }
        defer { stopping.withLock { $0 = false } }
        let asked = await MainActor.run { () -> Bool in
            guard vm.canRequestStop else { return false }
            return (try? vm.requestStop()) != nil
        }
        if asked {
            let clock = ContinuousClock()
            let deadline = clock.now + Self.gracefulStopTimeout
            while clock.now < deadline {
                if await MainActor.run(body: { vm.state == .stopped || vm.state == .error }) {
                    await closeWindow()
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            VZBackend.log.notice("vz_vm_force_stop")
        }
        try await forceStopOnMain()
        await closeWindow()
    }

    @MainActor private func forceStopOnMain() async throws {
        guard vm.canStop else { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            vm.stop { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    private func closeWindow() async {
        await MainActor.run { closeVMWindow(vm) }
    }

    func listen(port: UInt32, accept: @escaping @Sendable (FileHandle) -> Void) {
        acceptors.withLock { $0[port] = accept }
        Task { @MainActor in
            guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
                VZBackend.log.error("vz_no_socket_device")
                return
            }
            let listener = VZVirtioSocketListener()
            listener.delegate = self
            listeners[port] = listener
            device.setSocketListener(listener, forPort: port)
        }
    }

    // MARK: VZVirtioSocketListenerDelegate

    nonisolated func listener(
        _ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard let accept = acceptors.withLock({ $0[connection.destinationPort] }) else { return false }
        // The handle keeps the connection (and so its fd) alive for the whole life of the link.
        accept(GuestConnection.handle(fileDescriptor: connection.fileDescriptor, owner: connection))
        return true
    }

    // MARK: VZVirtualMachineDelegate

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        stoppedByItself(nil)
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        stoppedByItself(error)
    }

    private func stoppedByItself(_ error: (any Error)?) {
        Task { @MainActor in closeVMWindow(vm) }
        guard !stopping.withLock({ $0 }) else { return }
        onStop.withLock { $0 }?(error)
    }
}
#endif

/// The VM disk: a sparse file of the requested size, never allocated up front (macOS fills it
/// as the guest writes). `VMManager` calls this synchronously on its actor, so it must be quick.
public enum DiskImage {
    public static func createSparse(at url: URL, bytes: UInt64) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw VMError.failed("Creating the virtual machine's disk failed.")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: bytes)
    }
}

/// Whether a finished download is the whole file: an HTTP error status, an empty file or fewer
/// bytes than announced is an error, never a cached image.
public enum DownloadCheck {
    public static func validate(response: URLResponse?, expectedBytes: Int64, receivedBytes: Int64) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VMError.failed("The macOS image download failed (HTTP \(http.statusCode)).")
        }
        guard receivedBytes > 0 else { throw VMError.failed("The macOS image download is empty.") }
        if expectedBytes > 0, receivedBytes != expectedBytes {
            throw VMError.failed("The macOS image download stopped before the end.")
        }
    }
}

/// One URLSession download into `file`, with progress, cancellable through the task.
final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let file: URL
    private let progress: @Sendable (Double) -> Void
    private struct State {
        var cont: CheckedContinuation<Void, any Error>?
        var failure: (any Error)?
        /// The awaiting task was cancelled, possibly before `cont` was stored.
        var cancelled = false
    }

    private let state = Mutex(State())

    private init(file: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.file = file
        self.progress = progress
    }

    static func download(_ url: URL, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let downloader = Downloader(file: file, progress: progress)
        let session = URLSession(configuration: .default, delegate: downloader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                // A cancel that ran before this point found no continuation: answer it here.
                let cancelled = downloader.state.withLock { s -> Bool in
                    if !s.cancelled { s.cont = cont }
                    return s.cancelled
                }
                if cancelled {
                    task.cancel()
                    cont.resume(throwing: CancellationError())
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            downloader.state.withLock { $0.cancelled = true }
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    /// The temporary file is gone once this returns: it is checked and moved here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            let size = (try FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?
                .int64Value ?? 0
            try DownloadCheck.validate(
                response: downloadTask.response, expectedBytes: downloadTask.countOfBytesExpectedToReceive,
                receivedBytes: size)
            let fm = FileManager.default
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            try fm.moveItem(at: location, to: file)
        } catch {
            state.withLock { $0.failure = error }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (cont, failure) = state.withLock { s in
            defer { s.cont = nil }
            return (s.cont, s.failure)
        }
        if let error {
            let ns = error as NSError
            cont?.resume(throwing: ns.code == NSURLErrorCancelled ? CancellationError() : Self.readable(ns))
        } else if let failure {
            cont?.resume(throwing: failure)
        } else if task.response == nil {
            cont?.resume(throwing: VMError.failed("The macOS image download failed."))
        } else {
            cont?.resume()
        }
    }

    /// Network errors keep their system text (no file path in it); others get a fixed one.
    private static func readable(_ ns: NSError) -> any Error {
        ns.domain == NSURLErrorDomain
            ? VMError.failed("The macOS image download failed: \(ns.localizedDescription)")
            : VMError.failed("The macOS image download failed.")
    }
}
