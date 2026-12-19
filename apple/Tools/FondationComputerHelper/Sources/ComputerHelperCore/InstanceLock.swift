import Darwin
import Foundation

/// One helper per data folder (`computer.lock`, `flock`). The login item and a relaunch can
/// start two copies at once; both could pass the stale-socket check, and the later one would
/// unlink the earlier socket. The lock is taken before the socket and held for the process'
/// life (the kernel drops it on exit).
public final class InstanceLock: Sendable {
    private let fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    /// The lock, or `nil` when another process (or another open of the file) holds it. Creates
    /// the folder (0700) and the file (0600).
    public static func acquire(path: String) -> InstanceLock? {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return InstanceLock(fd: fd)
    }

    public func release() {
        flock(fd, LOCK_UN)
        close(fd)
    }
}
