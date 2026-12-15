import Darwin
import Foundation

public enum UnixLineServerError: Error, Equatable, Sendable {
    case pathTooLong
    /// Another process answers on the socket: this helper must not take it over.
    case alreadyRunning
    /// Something that is not a socket sits at the path; it is left alone.
    case notASocket
    case posix(String, Int32)
}

/// Unix socket server, one JSON line in, one JSON line out. The Rust `SocketHelperClient`
/// opens one connection per request; several lines on one connection are served in order.
///
/// At startup the folder is created (or reset) to mode 0700 and the socket file is set to
/// 0600. A stale socket left by a dead helper is replaced; a live one makes `init` throw
/// `alreadyRunning`.
public struct UnixLineServer: Sendable {
    public let path: String
    private let listener: Listener
    private let handler: @Sendable (String) async -> String

    /// Longest accepted request line; longer ones close the connection.
    static let maxLineBytes = 8 << 20

    public init(path: String, handler: @escaping @Sendable (String) async -> String) throws {
        self.path = path
        self.handler = handler
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard chmod(dir, 0o700) == 0 else { throw UnixLineServerError.posix("chmod_dir", errno) }
        try Self.removeStale(at: path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixLineServerError.posix("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        do {
            var addr = try UnixSocket.address(path)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { throw UnixLineServerError.posix("bind", errno) }
            guard chmod(path, 0o600) == 0 else { throw UnixLineServerError.posix("chmod", errno) }
            guard listen(fd, 16) == 0 else { throw UnixLineServerError.posix("listen", errno) }
            var st = stat()
            guard lstat(path, &st) == 0 else { throw UnixLineServerError.posix("stat", errno) }
            var pipeFds: [Int32] = [-1, -1]
            guard pipe(&pipeFds) == 0 else { throw UnixLineServerError.posix("pipe", errno) }
            listener = Listener(fd: fd, wakeRead: pipeFds[0], wakeWrite: pipeFds[1], inode: st.st_ino)
        } catch {
            close(fd)
            throw error
        }
    }

    /// Serves until `stop()`. Each request line is handled concurrently with the others.
    public func run() async {
        let listener = self.listener
        let handler = self.handler
        let path = self.path
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let thread = Thread {
                listener.acceptLoop(handler: handler)
                listener.closeAll(path: path)
                cont.resume()
            }
            thread.name = "UnixLineServer.accept"
            thread.start()
        }
    }

    /// Ends `run()`: no new connections, the socket file is removed if it is still ours.
    public func stop() {
        listener.wake()
    }

    private static func removeStale(at path: String) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { throw UnixLineServerError.notASocket }
        if let fd = try? UnixSocket.connect(path) {
            close(fd)
            throw UnixLineServerError.alreadyRunning
        }
        guard unlink(path) == 0 else { throw UnixLineServerError.posix("unlink", errno) }
    }
}

/// Owns the listening socket and the wake pipe. File descriptors never change after init.
private final class Listener: @unchecked Sendable {
    let fd: Int32
    let wakeRead: Int32
    let wakeWrite: Int32
    let inode: ino_t

    init(fd: Int32, wakeRead: Int32, wakeWrite: Int32, inode: ino_t) {
        self.fd = fd
        self.wakeRead = wakeRead
        self.wakeWrite = wakeWrite
        self.inode = inode
    }

    func wake() {
        var byte: UInt8 = 1
        _ = write(wakeWrite, &byte, 1)
    }

    func acceptLoop(handler: @escaping @Sendable (String) async -> String) {
        while true {
            var fds = [
                pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
            ]
            let n = poll(&fds, 2, -1)
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if fds[1].revents != 0 { return }
            guard fds[0].revents & Int16(POLLIN) != 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var one: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 60, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            Connection(fd: client, handler: handler).next()
        }
    }

    func closeAll(path: String) {
        close(fd)
        close(wakeRead)
        close(wakeWrite)
        var st = stat()
        if lstat(path, &st) == 0, st.st_ino == inode {
            unlink(path)
        }
    }
}

/// One client connection. Reads are blocking, on a global queue; only one step runs at a
/// time (read a line, answer it, read the next), so the buffer needs no lock.
private final class Connection: @unchecked Sendable {
    let fd: Int32
    let handler: @Sendable (String) async -> String
    var buffer: [UInt8] = []

    init(fd: Int32, handler: @escaping @Sendable (String) async -> String) {
        self.fd = fd
        self.handler = handler
    }

    func next() {
        DispatchQueue.global().async {
            guard let line = self.readLine() else {
                close(self.fd)
                return
            }
            Task {
                let reply = await self.handler(line)
                guard self.writeAll(reply + "\n") else {
                    close(self.fd)
                    return
                }
                self.next()
            }
        }
    }

    /// Next non-empty line without its terminator, or nil on EOF, error or an oversized line.
    private func readLine() -> String? {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                var lineBytes = Array(buffer[..<nl])
                buffer.removeSubrange(...nl)
                if lineBytes.last == UInt8(ascii: "\r") { lineBytes.removeLast() }
                if lineBytes.isEmpty { continue }
                return String(decoding: lineBytes, as: UTF8.self)
            }
            if buffer.count > UnixLineServer.maxLineBytes { return nil }
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[..<n])
        }
    }

    private func writeAll(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}

/// Small helpers shared with the tests (and the fixture of Task 19).
enum UnixSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw UnixLineServerError.pathTooLong
        }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }

    /// Connected client socket, or throws.
    static func connect(_ path: String) throws -> Int32 {
        var addr = try address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixLineServerError.posix("socket", errno) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            close(fd)
            throw UnixLineServerError.posix("connect", e)
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    /// One request, one reply, like `SocketHelperClient::exchange`.
    static func exchange(path: String, line: String) throws -> String {
        let fd = try connect(path)
        defer { close(fd) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let out = Array((line + "\n").utf8)
        var offset = 0
        while offset < out.count {
            let n = out[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { throw UnixLineServerError.posix("write", errno) }
            offset += n
        }
        var reply: [UInt8] = []
        var byte: UInt8 = 0
        while true {
            let n = read(fd, &byte, 1)
            guard n == 1 else { throw UnixLineServerError.posix("read", errno) }
            if byte == UInt8(ascii: "\n") { break }
            reply.append(byte)
        }
        return String(decoding: reply, as: UTF8.self)
    }
}
