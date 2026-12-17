import Foundation

/// Host end of one guest connection (`GuestProtocol`). `read` and `write` are the same vsock
/// connection in the helper and two pipes in tests.
///
/// A guest that does not answer never blocks a turn: the handshake (hello read and welcome
/// write) gives up after `helloTimeout`, each `forward` after `timeout`, both with
/// `guestUnavailable`, and either closes the link (a guest that stops reading would otherwise
/// hold the writer, and every later request behind it); the guest helper reconnects. The guest
/// is not trusted: the first line is capped (`GuestProtocol.maxFirstLineBytes`), an unreadable
/// hello closes the link, a reply only resumes the request of its own `id`, later hellos of
/// another protocol version are ignored and the rest reach `onHello` at most once per
/// `helloUpdateInterval` (newest wins).
public actor GuestLink {
    private enum Phase { case new, handshaking, ready, closed }

    private let read: FileHandle
    private let write: FileHandle
    private let writer: LineWriter
    private let timeout: Duration
    private let helloTimeout: Duration
    private let helloUpdateInterval: Duration
    private var phase = Phase.new
    private var lastHelloDelivery: ContinuousClock.Instant?
    private var heldHello: GuestHello?
    private var helloFlush: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var helloWaiter: CheckedContinuation<Data, any Error>?
    private var earlyLine: Data?
    private var pending: [String: CheckedContinuation<Data, any Error>] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var onHello: (@Sendable (GuestHello) -> Void)?

    /// The guest's last hello (first line or a later update).
    public private(set) var hello: GuestHello?
    /// The guest helper's version differs from the host's: a warning only, the link works.
    public private(set) var outdated = false

    public init(
        read: FileHandle, write: FileHandle, timeout: Duration = .seconds(120),
        helloTimeout: Duration = GuestProtocol.helloTimeout,
        helloUpdateInterval: Duration = GuestProtocol.helloUpdateInterval
    ) {
        self.read = read
        self.write = write
        self.writer = LineWriter(write)
        self.timeout = timeout
        self.helloTimeout = helloTimeout
        self.helloUpdateInterval = helloUpdateInterval
    }

    public var isConnected: Bool { phase == .ready }

    /// Called with each hello the guest sends after the handshake (its permissions changed).
    public func setOnHello(_ f: @escaping @Sendable (GuestHello) -> Void) { onHello = f }

    /// Reads the guest's hello, answers with the welcome. Another `protocolVersion` closes the
    /// link (`guestOutdated`); a silent or unreadable guest gives `guestUnavailable`.
    public func handshake(vmId: String, neverCapture: [String], hostHelperVersion: String) async throws
        -> GuestHello
    {
        guard phase == .new else { throw VMError.guestUnavailable }
        phase = .handshaking
        startReader()
        let helloTimeout = self.helloTimeout
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: helloTimeout) } catch { return }
            await self?.handshakeTimedOut()
        }
        defer { timer.cancel() }
        let line: Data
        do {
            line = try await waitHello()
        } catch {
            close()
            throw error
        }
        guard let first = try? JSONDecoder().decode(HelloLine.self, from: line).hello else {
            GuestProtocol.log.notice("guest_bad_hello")
            close()
            throw VMError.guestUnavailable
        }
        guard first.protocolVersion == GuestProtocol.version else {
            GuestProtocol.log.notice("guest_protocol_mismatch")
            close()
            throw VMError.guestOutdated
        }
        let welcome = LineIO.encode(WelcomeLine(welcome: GuestWelcome(vmId: vmId, neverCapture: neverCapture)))
        guard await writer.send(welcome), phase == .handshaking else {
            close()
            throw VMError.guestUnavailable
        }
        hello = first
        outdated = first.helperVersion != hostHelperVersion
        phase = .ready
        GuestProtocol.log.notice("guest_connected")
        if outdated { GuestProtocol.log.notice("guest_outdated") }
        return first
    }

    /// Sends one request line and waits for the reply line with the same `id`.
    public func forward(_ requestLine: Data) async throws -> Data {
        guard phase == .ready else { throw VMError.guestUnavailable }
        guard let id = try? JSONDecoder().decode(GuestLineProbe.self, from: requestLine).id else {
            throw VMError.invalidArgs("bad request")
        }
        guard pending[id] == nil else { throw VMError.invalidArgs("duplicate request id") }
        let timeout = self.timeout
        let writer = self.writer
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            timers[id] = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                await self?.timedOut(id)
            }
            writer.send(requestLine) { [weak self] ok in
                if !ok { Task { await self?.writeFailed(id) } }
            }
        }
    }

    /// Returns once the link is closed (end of file, error, `close`).
    public func waitClosed() async {
        if phase == .closed { return }
        await withCheckedContinuation { closeWaiters.append($0) }
    }

    /// Closes the link: pending requests fail with `guestUnavailable`.
    public func close() {
        guard phase != .closed else { return }
        LineIO.shutdown(read)
        LineIO.shutdown(write)
        reader?.cancel()
        ended()
    }

    // MARK: Reading

    private func startReader() {
        let lines = LineIO.lines(read)
        reader = Task { [weak self] in
            do {
                for try await line in lines {
                    guard let self else { return }
                    await self.received(line)
                }
            } catch {
                GuestProtocol.log.notice("guest_read_failed")
            }
            await self?.readerEnded()
        }
    }

    private func waitHello() async throws -> Data {
        return try await withCheckedThrowingContinuation { cont in
            if let earlyLine {
                self.earlyLine = nil
                cont.resume(returning: earlyLine)
            } else if phase == .closed {
                cont.resume(throwing: VMError.guestUnavailable)
            } else {
                helloWaiter = cont
            }
        }
    }

    private func received(_ line: Data) {
        switch phase {
        case .new, .closed:
            return
        case .handshaking:
            if let waiter = helloWaiter {
                helloWaiter = nil
                waiter.resume(returning: line)
            } else if earlyLine == nil {
                earlyLine = line
            }
        case .ready:
            guard let probe = try? JSONDecoder().decode(GuestLineProbe.self, from: line) else { return }
            if let update = probe.hello {
                guard update.protocolVersion == GuestProtocol.version else { return }
                hello = update
                deliverHello(update)
            } else if let id = probe.id, let cont = pending.removeValue(forKey: id) {
                timers.removeValue(forKey: id)?.cancel()
                cont.resume(returning: line)
            }
        }
    }

    /// The hello did not come, or the welcome could not be written, in time.
    private func handshakeTimedOut() {
        guard phase == .handshaking else { return }
        GuestProtocol.log.notice("guest_hello_timeout")
        close()
    }

    /// A request got no reply in time: the link is closed (the writer may be stuck on a guest
    /// that stopped reading); the guest helper reconnects.
    private func timedOut(_ id: String) {
        timers[id] = nil
        guard let cont = pending.removeValue(forKey: id) else { return }
        GuestProtocol.log.notice("guest_timeout")
        cont.resume(throwing: VMError.guestUnavailable)
        close()
    }

    /// At most one `onHello` per `helloUpdateInterval`; a hello arriving sooner is held and
    /// replaced by any newer one, then delivered when the interval ends.
    private func deliverHello(_ update: GuestHello) {
        let clock = ContinuousClock()
        let now = clock.now
        if let last = lastHelloDelivery, now - last < helloUpdateInterval {
            heldHello = update
            guard helloFlush == nil else { return }
            let wait = helloUpdateInterval - (now - last)
            helloFlush = Task { [weak self] in
                do { try await Task.sleep(for: wait) } catch { return }
                await self?.flushHeldHello()
            }
            return
        }
        lastHelloDelivery = now
        onHello?(update)
    }

    private func flushHeldHello() {
        helloFlush = nil
        guard phase == .ready, let update = heldHello else { return }
        heldHello = nil
        lastHelloDelivery = ContinuousClock().now
        onHello?(update)
    }

    private func writeFailed(_ id: String) {
        if let cont = pending.removeValue(forKey: id) {
            timers.removeValue(forKey: id)?.cancel()
            cont.resume(throwing: VMError.guestUnavailable)
        }
        close()
    }

    private func readerEnded() {
        guard phase != .closed else { return }
        ended()
    }

    private func ended() {
        let wasReady = phase == .ready
        phase = .closed
        if let waiter = helloWaiter {
            helloWaiter = nil
            waiter.resume(throwing: VMError.guestUnavailable)
        }
        let waiting = pending
        pending = [:]
        for (_, cont) in waiting { cont.resume(throwing: VMError.guestUnavailable) }
        for (_, timer) in timers { timer.cancel() }
        timers = [:]
        helloFlush?.cancel()
        helloFlush = nil
        let closers = closeWaiters
        closeWaiters = []
        for c in closers { c.resume() }
        if wasReady { GuestProtocol.log.notice("guest_disconnected") }
    }
}

/// The `FileHandle` of one guest connection whose fd belongs to `owner` (on the host, the
/// `VZVirtioSocketConnection`, which closes its fd when it is deallocated).
///
/// The handle keeps `owner` alive and never closes the fd itself. So the fd stays open for as
/// long as anything still uses the handle (the link, its reader thread, its writer queue) and
/// is closed once the last of them lets go, shortly after the link closes: `GuestLink.close`
/// shuts the socket down at once, the reader thread then sees the end of file and ends. Closing
/// the fd any sooner could let a still running `read(2)` reach a reused fd number.
public enum GuestConnection {
    nonisolated(unsafe) private static var ownerKey: UInt8 = 0

    public static func handle(fileDescriptor fd: Int32, owner: AnyObject) -> FileHandle {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        withUnsafeMutablePointer(to: &ownerKey) { key in
            objc_setAssociatedObject(handle, key, owner, .OBJC_ASSOCIATION_RETAIN)
        }
        return handle
    }
}
