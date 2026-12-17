import Foundation

// Model of the bots' macOS VMs. `VMStatus` is the wire shape of `VmInfo` in
// `crates/fondation-bots/src/vm.rs` (serde `rename_all = "camelCase"`); `VMSpec` is `VmSpec`,
// `ImageSource` is `ImageSource` (serde `tag = "kind"`).

public enum VMState: String, Codable, Sendable {
    case created, downloading, installing, stopped, starting, running, stopping, failed
}

public struct VMSpec: Codable, Equatable, Sendable {
    public var name: String
    public var cpuCount: Int
    public var memoryBytes: UInt64
    public var diskBytes: UInt64

    public init(name: String, cpuCount: Int, memoryBytes: UInt64, diskBytes: UInt64) {
        self.name = name
        self.cpuCount = cpuCount
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
    }
}

/// `{"kind":"latest"}` or `{"kind":"file","path":"..."}`.
public enum ImageSource: Codable, Equatable, Sendable {
    case latest
    case file(path: String)

    private enum CodingKeys: String, CodingKey { case kind, path }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "latest": self = .latest
        case "file": self = .file(path: try c.decode(String.self, forKey: .path))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown image kind \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .latest:
            try c.encode("latest", forKey: .kind)
        case .file(let path):
            try c.encode("file", forKey: .kind)
            try c.encode(path, forKey: .path)
        }
    }
}

/// What `<root>/<id>/config.json` holds.
public struct VMConfig: Codable, Equatable, Sendable {
    public var id: String
    public var spec: VMSpec
    public var state: VMState
    public var installed: Bool
    public var ipswBuild: String?
    public var hardwareModel: Data?
    public var machineIdentifier: Data?
    /// Minimums of the installed image, checked again when the VM is resized.
    public var imageMinCPU: Int?
    public var imageMinMemoryBytes: UInt64?
    /// The guest helper connected once with both permissions granted.
    public var guestReady: Bool
    public var error: String?
    public var createdAt: Date

    public init(
        id: String, spec: VMSpec, state: VMState = .created, installed: Bool = false,
        ipswBuild: String? = nil, hardwareModel: Data? = nil, machineIdentifier: Data? = nil,
        guestReady: Bool = false, error: String? = nil, createdAt: Date = Date()
    ) {
        self.id = id
        self.spec = spec
        self.state = state
        self.installed = installed
        self.ipswBuild = ipswBuild
        self.hardwareModel = hardwareModel
        self.machineIdentifier = machineIdentifier
        self.guestReady = guestReady
        self.error = error
        self.createdAt = createdAt
    }
}

/// `VmInfo` without `boundBotId` (the daemon fills it). Nil fields are left out of the JSON.
public struct VMStatus: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var state: VMState
    /// `download` or `install` while the image is fetched or installed.
    public var phase: String?
    public var progress: Double?
    public var cpuCount: Int
    public var memoryBytes: UInt64
    public var diskBytes: UInt64
    public var ipswBuild: String?
    public var installed: Bool
    public var guestConnected: Bool
    public var guestReady: Bool
    public var guestOutdated: Bool
    public var accessibility: Bool?
    public var screenRecording: Bool?
    /// Nil until a guest helper that reports it connects (older guests never do).
    public var inputMonitoring: Bool?
    public var error: String?
}

/// What this Mac allows. Wire keys of the daemon's `VmHost` (serde camelCase): `supported`,
/// `reason`, `maxCpu`, `maxMemoryBytes`.
public struct HostLimits: Codable, Sendable, Equatable {
    public static let unsupportedReason = "Virtual machines need a Mac with Apple silicon."

    public var isSupported: Bool
    public var reason: String?
    public var maxCPU: Int
    public var maxMemoryBytes: UInt64

    public init(isSupported: Bool, reason: String? = nil, maxCPU: Int, maxMemoryBytes: UInt64) {
        self.isSupported = isSupported
        self.reason = reason
        self.maxCPU = maxCPU
        self.maxMemoryBytes = maxMemoryBytes
    }

    private enum CodingKeys: String, CodingKey {
        case isSupported = "supported"
        case reason
        case maxCPU = "maxCpu"
        case maxMemoryBytes
    }
}

/// Result of `vm_host`: the daemon's `VmHost`, the host limits plus the defaults the apps
/// prefill (`defaultCpu`, `defaultMemoryBytes`, `defaultDiskBytes`, `minDiskBytes`).
public struct VMHostInfo: Codable, Sendable, Equatable {
    public var supported: Bool
    public var reason: String?
    public var maxCpu: Int
    public var maxMemoryBytes: UInt64
    public var defaultCpu: Int
    public var defaultMemoryBytes: UInt64
    public var defaultDiskBytes: UInt64
    public var minDiskBytes: UInt64

    public init(_ limits: HostLimits) {
        supported = limits.isSupported
        reason = limits.isSupported ? nil : (limits.reason ?? HostLimits.unsupportedReason)
        maxCpu = limits.maxCPU
        maxMemoryBytes = limits.maxMemoryBytes
        // Defaults never above what this Mac allows.
        defaultCpu = max(VMDefaults.minCPU, min(VMDefaults.cpu, limits.maxCPU))
        defaultMemoryBytes = max(VMDefaults.minMemoryBytes, min(VMDefaults.memoryBytes, limits.maxMemoryBytes))
        defaultDiskBytes = VMDefaults.diskBytes
        minDiskBytes = VMDefaults.minDiskBytes
    }
}

public enum VMDefaults {
    public static let minCPU = 2
    public static let minMemoryBytes: UInt64 = 4 << 30
    public static let minDiskBytes: UInt64 = 64 << 30
    public static let cpu = 4
    public static let memoryBytes: UInt64 = 8 << 30
    public static let diskBytes: UInt64 = 80 << 30
    /// Sanity cap on the disk size (the disk file is sparse, but a typo must not pass).
    public static let maxDiskBytes: UInt64 = 4 << 40
    /// Longest VM name, in characters.
    public static let maxNameLength = 80
}
