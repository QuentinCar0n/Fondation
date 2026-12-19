import Foundation

// An iPhone and a Mac on different releases. The daemon (`crates/fondation-protocol`) speaks
// protocol `protocol_version` and accepts apps from `min_protocol_version` up; this app speaks
// `WireProtocol.version` and works with daemons from `WireProtocol.oldestDaemon` up. Inside that
// range every value decodes leniently (unknown fields and enum values are ignored or kept as
// text, an unreadable list element is skipped). Outside it the app says which device to update.
// Golden payloads shared with Rust: crates/fondation-protocol/tests/fixtures/wire.

/// The wire protocol of this app.
public enum WireProtocol {
    /// Same number as `PROTOCOL_VERSION` in `crates/fondation-protocol/src/lib.rs`.
    public static let version: UInt16 = 2
    /// Oldest daemon protocol whose routes and payloads this app still reads.
    public static let oldestDaemon: UInt16 = 1
}

/// Whether this app and the daemon it talks to can work together.
public enum ProtocolCompatibility: Equatable, Sendable {
    case compatible
    /// The daemon is older than this app supports: update Fondation on that Mac.
    case updateDaemon(machine: String, daemonVersion: String)
    /// The daemon no longer accepts this app's protocol: update this app.
    case updateThisApp(machine: String, daemonVersion: String)

    public init(environment: EnvironmentDescriptor?,
                appProtocol: UInt16 = WireProtocol.version,
                oldestDaemon: UInt16 = WireProtocol.oldestDaemon) {
        guard let env = environment else { self = .compatible; return }
        let machine = env.name.isEmpty ? "the Mac" : env.name
        if env.protocolVersion < oldestDaemon {
            self = .updateDaemon(machine: machine, daemonVersion: env.daemonVersion)
        } else if appProtocol < (env.minProtocolVersion ?? 1) {
            self = .updateThisApp(machine: machine, daemonVersion: env.daemonVersion)
        } else {
            self = .compatible
        }
    }

    public var isCompatible: Bool { self == .compatible }

    /// Short title of the "update the other device" state, nil when compatible.
    public var title: String? {
        switch self {
        case .compatible: nil
        case .updateDaemon(let machine, _): "Update Fondation on \(machine)"
        case .updateThisApp: "Update this app"
        }
    }

    /// One sentence that says why and what to do.
    public var message: String? {
        switch self {
        case .compatible:
            return nil
        case .updateDaemon(let machine, let version):
            return "\(machine) runs Fondation \(version), too old for this app. Update Fondation on \(machine), then reconnect."
        case .updateThisApp(let machine, let version):
            return "\(machine) runs Fondation \(version), which no longer works with this version of the app. Update this app, then reconnect."
        }
    }
}

public extension FondationStoreViewModel {
    /// Compatibility with the daemon of the current shell (compatible until a shell arrives).
    var protocolCompatibility: ProtocolCompatibility {
        ProtocolCompatibility(environment: shell?.environment)
    }
}

// MARK: - Lenient decoding of the shell

extension EnvironmentDescriptor {
    /// Only the id is required: a daemon of another version that drops or retypes a field still
    /// shows its threads, and its `protocol_version` (default 1) says what to update.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        environmentId = try c.decode(String.self, forKey: .environmentId)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        hostname = (try? c.decodeIfPresent(String.self, forKey: .hostname)) ?? ""
        os = (try? c.decodeIfPresent(String.self, forKey: .os)) ?? ""
        arch = (try? c.decodeIfPresent(String.self, forKey: .arch)) ?? ""
        alwaysOn = (try? c.decodeIfPresent(Bool.self, forKey: .alwaysOn)) ?? false
        protocolVersion = (try? c.decodeIfPresent(UInt16.self, forKey: .protocolVersion)) ?? 1
        minProtocolVersion = try? c.decodeIfPresent(UInt16.self, forKey: .minProtocolVersion)
        daemonVersion = (try? c.decodeIfPresent(String.self, forKey: .daemonVersion)) ?? ""
        idleRssKb = (try? c.decodeIfPresent(UInt64.self, forKey: .idleRssKb)) ?? 0
        routes = (try? c.decodeIfPresent([String].self, forKey: .routes)) ?? []
        tailscaleIp = try? c.decodeIfPresent(String.self, forKey: .tailscaleIp)
        capabilities = try? c.decodeIfPresent([String].self, forKey: .capabilities)
        extensions = (try? c.decodeIfPresent(LossyArray<ExtensionDescriptor>.self, forKey: .extensions))?.items
    }
}

extension ShellSnapshot {
    /// Lossy `projects` and `active_threads`: one row this app cannot read (a newer daemon's
    /// shape) is skipped instead of failing the whole shell, which left the app empty.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        environment = try c.decode(EnvironmentDescriptor.self, forKey: .environment)
        projects = (try c.decodeIfPresent(LossyArray<Project>.self, forKey: .projects))?.items ?? []
        activeThreads = (try c.decodeIfPresent(LossyArray<ThreadSummary>.self, forKey: .activeThreads))?.items ?? []
        settledCount = (try? c.decodeIfPresent(UInt64.self, forKey: .settledCount)) ?? 0
        cursorSeq = (try? c.decodeIfPresent(UInt64.self, forKey: .cursorSeq)) ?? 0
    }
}
