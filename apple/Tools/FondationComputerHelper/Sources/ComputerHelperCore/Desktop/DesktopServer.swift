import Darwin
import Foundation
import Synchronization

/// The remote desktop socket, `<data>/desktop.sock` (spec 2026-12-16 section 5.1): the daemon
/// connects, sends JSON lines (the first one `hello` with the token), and reads binary frames.
///
/// - The folder is created (or reset) to 0700 and the socket file is 0600, like
///   `UnixLineServer`. A stale socket is replaced, a live one makes `init` throw
///   `UnixLineServerError.alreadyRunning`.
/// - Each connection is checked with `peerAllowed` at accept (the daemon peer check), then
///   must send a good `hello` within `helloTimeout`; a wrong token or version closes it.
/// - One daemon connection at a time: an authenticated connection replaces the previous one,
///   which is closed (its `disconnected` runs).
public final class DesktopServer: Sendable {
    public struct Handlers: Sendable {
        /// A connection passed `hello`; it is now the current one.
        public var connected: @Sendable (DesktopConnection) -> Void
        /// A command of the current connection (never `hello`), in order, on its reader thread.
        public var received: @Sendable (DesktopCommand, DesktopConnection) -> Void
        /// An authenticated connection ended (closed by the daemon, replaced, or stopped).
        public var disconnected: @Sendable (DesktopConnection) -> Void

        public init(
            connected: @escaping @Sendable (DesktopConnection) -> Void,
            received: @escaping @Sendable (DesktopCommand, DesktopConnection) -> Void,
            disconnected: @escaping @Sendable (DesktopConnection) -> Void
        ) {
            self.connected = connected
            self.received = received
            self.disconnected = disconnected
        }
    }

    public let path: String
    private let fd: Int32
    private let wakeRead: Int32
    private let wakeWrite: Int32
    private let inode: ino_t
    private let expectedToken: @Sendable () -> String?
    private let peerAllowed: @Sendable (ConnectionPeer?) -> Bool
    private let handlers: Handlers
    private let helloTimeout: Int
    private let maxLineBytes: Int
    private let phase = Mutex<Phase>(.idle)
    private let current = Mutex<DesktopConnection?>(nil)
    private let nextId = Atomic<UInt64>(1)

    enum Phase { case idle, running, stopping, closed }

    /// `expectedToken`: read at every hello (the daemon rewrites `computer.token` at each
    /// start). `peerAllowed`: the peer check run at accept, before any byte is read.
    public init(
        path: String, expectedToken: @escaping @Sendable () -> String?,
        peerAllowed: @escaping @Sendable (ConnectionPeer?) -> Bool = { _ in true },
        helloTimeoutSeconds: Int = 5, maxLineBytes: Int = 2 << 20, handlers: Handlers
    ) throws {
        self.path = path
        self.expectedToken = expectedToken
        self.peerAllowed = peerAllowed
        self.handlers = handlers
        self.helloTimeout = helloTimeoutSeconds
        self.maxLineBytes = maxLineBytes
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(dir, 0o700) == 0 else { throw UnixLineServerError.posix("chmod_dir", errno) }
        try Self.removeStale(at: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixLineServerError.posix("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        do {
            var addr = try UnixSocket.address(path)
            // The folder is 0700 already, so nobody else reaches the file before the chmod.
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { throw UnixLineServerError.posix("bind", errno) }
            guard chmod(path, 0o600) == 0 else { throw UnixLineServerError.posix("chmod", errno) }
            guard listen(fd, 4) == 0 else { throw UnixLineServerError.posix("listen", errno) }
            var st = stat()
            guard lstat(path, &st) == 0 else { throw UnixLineServerError.posix("stat", errno) }
            var pipeFds: [Int32] = [-1, -1]
            guard pipe(&pipeFds) == 0 else { throw UnixLineServerError.posix("pipe", errno) }
            _ = fcntl(pipeFds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(pipeFds[1], F_SETFD, FD_CLOEXEC)
            self.fd = fd
            self.wakeRead = pipeFds[0]
            self.wakeWrite = pipeFds[1]
            self.inode = st.st_ino
        } catch {
            close(fd)
            throw error
        }
    }

    /// Accepts on its own thread until `stop()`. Returns at once; calling it twice does
    /// nothing.
    public func start() {
        let begin = phase.withLock { p -> Bool in
            guard p == .idle else { return false }
            p = .running
            return true
        }
        guard begin else { return }
        let thread = Thread { [self] in
            acceptLoop()
            finish()
        }
        thread.name = "DesktopServer.accept"
        thread.start()
    }

    /// No new connections, the current one is closed, the socket file removed if still ours.
    public func stop() {
        phase.withLock { p in
            switch p {
            case .idle:
                closeListener()
                p = .closed
            case .running:
                var byte: UInt8 = 1
                _ = write(wakeWrite, &byte, 1)
                p = .stopping
            case .stopping, .closed:
                break
            }
        }
        current.withLock { $0 }?.close()
    }

    /// The authenticated connection, if any.
    public var connection: DesktopConnection? { current.withLock { $0 } }

    private func finish() {
        phase.withLock { p in
            guard p != .closed else { return }
            closeListener()
            p = .closed
        }
    }

    private func closeListener() {
        Darwin.close(fd)
        Darwin.close(wakeRead)
        Darwin.close(wakeWrite)
        var st = stat()
        if lstat(path, &st) == 0, st.st_ino == inode { unlink(path) }
    }

    private func acceptLoop() {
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
            let peer = ConnectionPeer.of(socket: client)
            let id = nextId.wrappingAdd(1, ordering: .relaxed).oldValue
            let thread = Thread { [self] in serve(client: client, peer: peer, id: id) }
            thread.name = "DesktopServer.connection"
            thread.start()
        }
    }

    /// One connection: peer check, hello, then commands until it closes.
    private func serve(client: Int32, peer: ConnectionPeer?, id: UInt64) {
        guard peerAllowed(peer) else {
            Darwin.close(client)
            return
        }
        var timeout = timeval(tv_sec: helloTimeout, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var reader = LineReader(fd: client, maxLineBytes: maxLineBytes)
        guard case .line(let first) = reader.next(),
            DesktopAuth.accepts(DesktopCommand.decode(first), expectedToken: expectedToken())
        else {
            Darwin.close(client)
            return
        }
        // Commands may be minutes apart: no read timeout once authenticated.
        var none = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        var sendTimeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))

        let connection = DesktopConnection(fd: client, id: id)
        let stopped = phase.withLock { $0 != .running }
        if stopped {
            connection.close()
            connection.finish()
            return
        }
        let previous = current.withLock { c -> DesktopConnection? in
            defer { c = connection }
            return c
        }
        previous?.close()
        handlers.connected(connection)
        while true {
            switch reader.next() {
            case .line(let line):
                guard let command = DesktopCommand.decode(line) else { continue }
                if case .hello = command { continue }
                handlers.received(command, connection)
            case .tooLong, .closed:
                connection.close()
                current.withLock { c in
                    if c === connection { c = nil }
                }
                handlers.disconnected(connection)
                connection.finish()
                return
            }
        }
    }

    private static func removeStale(at path: String) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { throw UnixLineServerError.notASocket }
        if let fd = try? UnixSocket.connect(path) {
            Darwin.close(fd)
            throw UnixLineServerError.alreadyRunning
        }
        guard unlink(path) == 0 else { throw UnixLineServerError.posix("unlink", errno) }
    }
}

/// The write side of one authenticated daemon connection. Writes go through one serial queue.
/// Video frames are droppable: while more than `maxQueuedFrames` wait, new ones are dropped
/// and `needsKeyframe` is raised so the encoder sends a keyframe next (a decoder cannot resume
/// after a dropped inter frame). Everything else (format, events, clipboard) is never dropped.
public final class DesktopConnection: Sendable {
    public let id: UInt64
    private let fd: Int32
    private let queue = DispatchQueue(label: "fondation.desktop.write", qos: .userInteractive)
    private let state = Mutex<WriteState>(WriteState())

    public static let maxQueuedFrames = 6

    struct WriteState {
        var closed = false
        var queuedFrames = 0
        var needsKeyframe = false
        var fdClosed = false
    }

    init(fd: Int32, id: UInt64) {
        self.fd = fd
        self.id = id
    }

    /// Sends one packet. `frame`: a kind 2 video frame (droppable), `keyframe` its flag; a
    /// keyframe is never dropped and clears `needsKeyframe`.
    public func send(_ packet: Data, frame: Bool = false, keyframe: Bool = false) {
        let accept = state.withLock { s -> Bool in
            if s.closed { return false }
            guard frame else { return true }
            if keyframe {
                s.needsKeyframe = false
            } else if s.needsKeyframe || s.queuedFrames >= Self.maxQueuedFrames {
                s.needsKeyframe = true
                return false
            }
            s.queuedFrames += 1
            return true
        }
        guard accept else { return }
        queue.async { [self] in
            let ok = state.withLock { $0.closed } ? false : writeAll(packet)
            state.withLock { s in
                if frame { s.queuedFrames -= 1 }
                if !ok {
                    s.closed = true
                    if !s.fdClosed { shutdown(fd, SHUT_RDWR) }
                }
            }
        }
    }

    /// True when a frame was dropped since the last keyframe: the next frame must be one.
    public var needsKeyframe: Bool { state.withLock { $0.needsKeyframe } }

    public var isClosed: Bool { state.withLock { $0.closed } }

    /// Ends the connection: the reader sees end of file and calls `disconnected`.
    public func close() {
        state.withLock { s in
            s.closed = true
            if !s.fdClosed { shutdown(fd, SHUT_RDWR) }
        }
    }

    /// Called once by the reader thread when it is done: waits for queued writes, then closes
    /// the descriptor.
    func finish() {
        queue.sync {}
        let close = state.withLock { s -> Bool in
            defer { s.fdClosed = true }
            return !s.fdClosed
        }
        if close { Darwin.close(fd) }
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base + offset, raw.count - offset)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }
}

/// Line reader over a socket. Lines end with `\n` (a trailing `\r` is dropped), blank lines
/// are skipped.
struct LineReader {
    enum Result { case line(String), tooLong, closed }

    let fd: Int32
    let maxLineBytes: Int
    private var buffer: [UInt8] = []
    private var scanned = 0

    init(fd: Int32, maxLineBytes: Int) {
        self.fd = fd
        self.maxLineBytes = maxLineBytes
    }

    mutating func next() -> Result {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            if let nl = buffer[scanned...].firstIndex(of: UInt8(ascii: "\n")) {
                var line = Array(buffer[..<nl])
                buffer.removeSubrange(...nl)
                scanned = 0
                if line.last == UInt8(ascii: "\r") { line.removeLast() }
                if line.isEmpty { continue }
                if line.count > maxLineBytes { return .tooLong }
                return .line(String(decoding: line, as: UTF8.self))
            }
            scanned = buffer.count
            if buffer.count > maxLineBytes { return .tooLong }
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return .closed }
            buffer.append(contentsOf: chunk[..<n])
        }
    }
}
