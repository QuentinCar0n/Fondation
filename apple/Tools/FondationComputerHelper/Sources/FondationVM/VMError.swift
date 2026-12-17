import Foundation

/// Errors of the VM control requests. The daemon decides on `code`, never on the text
/// (`crates/fondation-bots/src/vm.rs`, `VmError::Code`).
public enum VMError: Error, Equatable, Sendable {
    case notFound
    case notReady
    case busy
    case limit
    case notRunning
    case guestUnavailable
    case guestOutdated
    case unsupportedHost
    case invalidArgs(String)
    case failed(String)

    public var code: String {
        switch self {
        case .notFound: "vm_not_found"
        case .notReady: "vm_not_ready"
        case .busy: "vm_busy"
        case .limit: "vm_limit"
        case .notRunning: "vm_not_running"
        case .guestUnavailable: "guest_unavailable"
        case .guestOutdated: "guest_outdated"
        case .unsupportedHost: "unsupported_host"
        case .invalidArgs: "invalid_args"
        case .failed: "error"
        }
    }

    /// Text for people. Fixed per case, except the two cases that carry their own text.
    public var message: String {
        switch self {
        case .notFound: "No such virtual machine."
        case .notReady: "The virtual machine is not installed."
        case .busy: "The virtual machine is busy."
        case .limit: "Two virtual machines are already running on this Mac."
        case .notRunning: "The virtual machine is not running."
        case .guestUnavailable: "The guest helper in the VM does not answer."
        case .guestOutdated: "The guest helper in the VM is outdated."
        case .unsupportedHost: HostLimits.unsupportedReason
        case .invalidArgs(let m), .failed(let m): m
        }
    }
}

extension VMError: LocalizedError {
    public var errorDescription: String? { message }
}

/// Readable text of any error, stored in `VMConfig.error`.
func errorText(_ error: any Error) -> String {
    if let e = error as? VMError { return e.message }
    let text = (error as NSError).localizedDescription
    return text.isEmpty ? "The operation failed." : text
}
