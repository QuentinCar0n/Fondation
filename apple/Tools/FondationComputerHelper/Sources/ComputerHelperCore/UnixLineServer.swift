import Darwin
import Foundation
import Synchronization

public enum UnixLineServerError: Error, Equatable, Sendable {
    case pathTooLong
    /// Another process answers on the socket: this helper must not take it over.
    case alreadyRunning
    /// Something that is not a socket sits at the path; it is left alone.
    case notASocket
    case posix(String, Int32)
}

/// Unix socket server, one JSON line in, one JSON line out. The Rust `SocketHelperClient`
/// opens one connection per request; several lines on one connection are answered in order.
///
/// At startup the folder is created (or reset) to mode 0700 and the socket file is set to
/// 0600. A stale socket left by a dead helper is replaced; a live one makes `init` throw
/// `alreadyRunning`.
///
/// Each connection has its own thread. While a request is handled, the thread watches the
/// connection: if the peer hangs up, the handler's task is cancelled (a long tool stops at
/// its next `ToolContext.checkInterrupted()`). A line longer than `maxLineBytes` is answered
/// with `invalid_args` `line too long`, then the connection is closed.
///
/// The peer of each connection (`ConnectionPeer`, read at accept) is handed to a handler built
/// with `peerHandler`; the router uses it to tell the daemon from any other local process.
public struct UnixLineServer: Sendable {
    public typealias PeerHandler = @Sendable (String, ConnectionPeer?) async -> String

    public let path: String
    private let listener: Listener
    private let handler: PeerHandler
    private let maxLineBytes: Int

    /// Reply to an oversized line (its id cannot be read).
    static let lineTooLongReply =
        #"{"error":{"code":"invalid_args","message":"line too long"},"id":"","ok":false}"#

    public init(
        path: String, maxLineBytes: Int = 8 << 20,
        handler: @escaping @Sendable (String) async -> String
    ) throws {
        try self.init(path: path, maxLineBytes: maxLineBytes, peerHandler: { line, _ in await handler(line) })
    }

    public init(
        path: String, maxLineBytes: Int = 8 << 20, peerHandler: @escaping PeerHandler
    ) throws {
        self.path = path
        self.handler = peerHandler
        self.maxLineBytes = maxLineBytes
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
            _ = fcntl(pipeFds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(pipeFds[1], F_SETFD, FD_CLOEXEC)
            listener = Listener(
                fd: fd, wakeRead: pipeFds[0], wakeWrite: pipeFds[1], inode: st.st_ino, path: path)
        } catch {
            close(fd)
            throw error
        }
    }

    /// Serves until `stop()` or until the calling task is cancelled. Returns at once if the
    /// server was already stopped or is already running elsewhere.
    public func run() async {
        guard listener.begin() else { return }
        let listener = self.listener
        let handler = self.handler
        let maxLineBytes = self.maxLineBytes
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let thread = Thread {
                    listener.acceptLoop(handler: handler, maxLineBytes: maxLineBytes)
                    listener.finish()
                    cont.resume()
                }
                thread.name = "UnixLineServer.accept"
                thread.start()
            }
        } onCancel: {
            listener.stop()
        }
    }

    /// Ends `run()`: no new connections, the socket file is removed if it is still ours.
    /// Safe to call more than once, before or after `run()`.
    public func stop() {
        listener.stop()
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

/// Owns the listening socket and the wake pipe. Every change of `phase` and every use of the
/// wake pipe or close happens under the lock, so `stop` never writes to a closed descriptor
/// and descriptors are closed once.
private final class Listener: Sendable {
    enum Phase { case idle, running, stopping, closed }

    let fd: Int32
    let wakeRead: Int32
    let wakeWrite: Int32
    let inode: ino_t
    let path: String
    private let phase = Mutex<Phase>(.idle)

    init(fd: Int32, wakeRead: Int32, wakeWrite: Int32, inode: ino_t, path: String) {
        self.fd = fd
        self.wakeRead = wakeRead
        self.wakeWrite = wakeWrite
        self.inode = inode
        self.path = path
    }

    /// True if the caller now owns the accept loop.
    func begin() -> Bool {
        phase.withLock { p in
            guard p == .idle else { return false }
            p = .running
            return true
        }
    }

    func stop() {
        phase.withLock { p in
            switch p {
            case .idle:
                closeAll()
                p = .closed
            case .running:
                var byte: UInt8 = 1
                _ = write(wakeWrite, &byte, 1)
                p = .stopping
            case .stopping, .closed:
                break
            }
        }
    }

    /// Called once by the accept thread when its loop ends.
    func finish() {
        phase.withLock { p in
            guard p != .closed else { return }
            closeAll()
            p = .closed
        }
    }

    private func closeAll() {
        close(fd)
        close(wakeRead)
        close(wakeWrite)
        var st = stat()
        if lstat(path, &st) == 0, st.st_ino == inode {
            unlink(path)
        }
    }

    func acceptLoop(handler: @escaping UnixLineServer.PeerHandler, maxLineBytes: Int) {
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
            guard client >= 0 else {
                if errno == EMFILE || errno == ENFILE { usleep(100_000) }
                continue
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var one: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 60, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let connection = Connection(
                fd: client, peer: ConnectionPeer.of(socket: client), handler: handler,
                maxLineBytes: maxLineBytes)
            let thread = Thread { connection.serve() }
            thread.name = "UnixLineServer.connection"
            thread.start()
        }
    }
}

/// The reply of one request, handed from its task to the connection thread.
private final class ReplySlot: Sendable {
    private let value = Mutex<String?>(nil)
    let done = DispatchSemaphore(value: 0)

    func put(_ reply: String) {
        value.withLock { $0 = reply }
        done.signal()
    }

    func take() -> String? { value.withLock { $0 } }
}

/// One client connection, served by its own thread: read a line, run the handler in a task
/// while watching for a hang-up, write the reply, repeat. Unchecked because the mutable
/// buffer is confined to that one thread: the handler task only gets the line and the slot.
private final class Connection: @unchecked Sendable {
    enum ReadResult { case line(String), tooLong, closed }

    let fd: Int32
    let peer: ConnectionPeer?
    let handler: UnixLineServer.PeerHandler
    let maxLineBytes: Int
    var buffer: [UInt8] = []
    /// Bytes of `buffer` already known to hold no newline.
    var scanned = 0

    init(
        fd: Int32, peer: ConnectionPeer?, handler: @escaping UnixLineServer.PeerHandler,
        maxLineBytes: Int
    ) {
        self.fd = fd
        self.peer = peer
        self.handler = handler
        self.maxLineBytes = maxLineBytes
    }

    func serve() {
        defer { close(fd) }
        while true {
            switch readLine() {
            case .closed:
                return
            case .tooLong:
                _ = writeAll(UnixLineServer.lineTooLongReply + "\n")
                return
            case .line(let line):
                let slot = ReplySlot()
                let handler = self.handler
                let peer = self.peer
                let task = Task {
                    slot.put(await handler(line, peer))
                }
                var hungUp = false
                while slot.done.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                    if !hungUp && peerClosed() {
                        task.cancel()
                        hungUp = true
                    }
                }
                if hungUp { return }
                guard let reply = slot.take(), writeAll(reply + "\n") else { return }
            }
        }
    }

    /// True when the peer has closed its side (readable with zero bytes pending) or the
    /// socket is in error. Pending data (a next line) is not a close.
    private func peerClosed() -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, 0) > 0 else { return false }
        if p.revents & Int16(POLLERR | POLLNVAL) != 0 { return true }
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if n == 0 { return true }
        if n < 0 { return errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR }
        return false
    }

    private func readLine() -> ReadResult {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let nl = buffer[scanned...].firstIndex(of: UInt8(ascii: "\n")) {
                var lineBytes = Array(buffer[..<nl])
                buffer.removeSubrange(...nl)
                scanned = 0
                if lineBytes.last == UInt8(ascii: "\r") { lineBytes.removeLast() }
                if lineBytes.isEmpty { continue }
                if lineBytes.count > maxLineBytes { return .tooLong }
                return .line(String(decoding: lineBytes, as: UTF8.self))
            }
            scanned = buffer.count
            if buffer.count > maxLineBytes { return .tooLong }
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return .closed }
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
