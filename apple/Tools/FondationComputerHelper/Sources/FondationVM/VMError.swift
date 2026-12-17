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

/// Readable text of any error, stored in `VMConfig.error` and shown by the apps. File errors
/// get a fixed text: their `localizedDescription` names files and paths.
func errorText(_ error: any Error) -> String {
    if let e = error as? VMError { return e.message }
    let ns = error as NSError
    if ns.domain == vzErrorDomain {
        VMStorage.log.error("vm_vz_error code=\(ns.code, privacy: .public)")
        return vzErrorText(code: ns.code)
    }
    if let posix = posixCode(ns) {
        if posix == ENOSPC { return "Not enough disk space." }
        return "A file operation failed (\(String(cString: strerror(posix))))."
    }
    if ns.domain == NSCocoaErrorDomain {
        if ns.code == NSFileWriteOutOfSpaceError { return "Not enough disk space." }
        return "A file operation failed (error \(ns.code))."
    }
    let text = ns.localizedDescription
    return text.isEmpty ? "The operation failed." : text
}

/// The POSIX code of an error, or of the error it wraps.
private func posixCode(_ ns: NSError) -> Int32? {
    if ns.domain == NSPOSIXErrorDomain { return Int32(ns.code) }
    if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
        return Int32(underlying.code)
    }
    return nil
}

/// `VZErrorDomain` (Virtualization.framework), spelled here so this file needs no VZ import.
let vzErrorDomain = "VZErrorDomain"

/// Fixed text for each Virtualization.framework error code: their own descriptions may name
/// the disk image or another file, and this text is stored and shown in the apps.
func vzErrorText(code: Int) -> String {
    switch code {
    case 2, 3, 4: "The virtual machine configuration is not valid on this Mac."
    case 5: "The virtual machine's disk image is unreadable."
    case 6: VMError.limit.message
    case 7: "The virtual machine's network failed."
    case 8: "Not enough disk space."
    case 9: "The operation was cancelled."
    case 10: "This Mac does not support this virtual machine."
    case 10001, 10002, 10003, 10004, 10005: "The macOS image could not be loaded."
    case 10006: "This Mac needs a macOS update to install this image."
    case 10007: "The macOS installation failed."
    default: "The virtual machine failed (code \(code))."
    }
}
