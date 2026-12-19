import Foundation

/// A restore image (IPSW) and what it needs.
public struct RestoreImageInfo: Sendable {
    public var url: URL
    public var build: String
    public var minCPU: Int
    public var minMemoryBytes: UInt64
    public var hardwareModel: Data

    public init(url: URL, build: String, minCPU: Int, minMemoryBytes: UInt64, hardwareModel: Data) {
        self.url = url
        self.build = build
        self.minCPU = minCPU
        self.minMemoryBytes = minMemoryBytes
        self.hardwareModel = hardwareModel
    }
}

/// A started VM.
public protocol VMHandle: AnyObject, Sendable {
    func stop() async throws
    /// Called once when the VM stops by itself (guest shutdown, nil) or fails (the error).
    func setOnStop(_ f: @escaping @Sendable ((any Error)?) -> Void)
    /// Accepts the guest's vsock connections on `port`.
    func listen(port: UInt32, accept: @escaping @Sendable (FileHandle) -> Void)
}

/// Virtualization.framework behind a protocol, so `VMManager` is testable without it
/// (`VZBackend`, Task 10, is the real one).
public protocol VirtualizationBackend: Sendable {
    func hostLimits() -> HostLimits
    func latestRestoreImage() async throws -> RestoreImageInfo
    func restoreImage(at file: URL) async throws -> RestoreImageInfo
    func download(_ url: URL, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws
    /// Creates `aux.img` and `disk.img` in `dir`; returns the new machine identifier.
    func preparePlatform(dir: URL, image: RestoreImageInfo, diskBytes: UInt64) throws -> Data
    func install(config: VMConfig, dir: URL, ipsw: URL, progress: @escaping @Sendable (Double) -> Void) async throws
    func start(config: VMConfig, dir: URL, share: URL) async throws -> any VMHandle
}
