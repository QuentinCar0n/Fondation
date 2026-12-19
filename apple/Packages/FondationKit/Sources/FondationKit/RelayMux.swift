import Foundation

/// Frame bookkeeping of the Fondation Connect multiplexer, mux v2 (daemon side:
/// `crates/fondation-remote/src/cloud_mux.rs`).
///
/// Every reliable frame (OPEN, DATA, CLOSE, CONTROL) gets an implicit sequence number and stays
/// buffered until the daemon acknowledges it. When the link dies (Wi-Fi to LTE, a relay
/// redeploy, a suspended app), the next Noise channel resumes the session: each side says how
/// many frames it received and the other one sends the rest again, in order. Streams above the
/// tunnel (HTTP requests, the event WebSocket, the terminal, the browser preview) never see the
/// drop. A daemon without v2 answers without `mux`: the tunnel then behaves like v1 (streams
/// end with their link).
///
/// Pure value type, so it is tested without sockets (`RelayMuxTests`).
public struct RelayMuxState: Sendable {
    public static let frameOpen: UInt8 = 1
    public static let frameData: UInt8 = 2
    public static let frameClose: UInt8 = 3
    public static let frameControl: UInt8 = 4
    public static let frameAck: UInt8 = 5
    public static let version = 2
    /// Unacknowledged bytes after which local readers pause (backpressure).
    public static let maxUnackedBytes = 8 << 20
    /// An ACK leaves after this many received frames (or after a short delay).
    public static let ackEvery = 32

    public enum Incoming: Equatable, Sendable {
        case ack
        case frame(kind: UInt8, stream: UInt32, body: Data)
        case invalid
    }

    /// Session id the daemon gave (hex), nil before the first v2 handshake.
    public private(set) var sessionID: String?
    /// True once the daemon negotiated mux v2 on the current session.
    public private(set) var resumable = false
    public private(set) var txSeq: UInt64 = 0
    public private(set) var rxCount: UInt64 = 0
    public private(set) var unackedBytes = 0
    public private(set) var sinceAck = 0
    public private(set) var retransmitted = 0
    private var unacked: [(seq: UInt64, plain: Data)] = []
    private var head = 0

    public init() {}

    public var unackedFrames: Int { unacked.count - head }
    public var overWindow: Bool { resumable && unackedBytes >= Self.maxUnackedBytes }

    public static func frame(_ kind: UInt8, _ stream: UInt32, _ body: Data = Data()) -> Data {
        var d = Data(capacity: 5 + body.count)
        d.append(kind)
        withUnsafeBytes(of: stream.bigEndian) { d.append(contentsOf: $0) }
        d.append(body)
        return d
    }

    /// Fields added to the handshake hello (message 1 payload, encrypted).
    public var hello: [String: Any] {
        var h: [String: Any] = ["client": "fondation-apple", "mux": Self.version]
        if let sessionID {
            h["resume"] = sessionID
            h["rx"] = rxCount
        }
        return h
    }

    /// Registers an outgoing reliable frame and returns its plaintext.
    public mutating func outgoing(_ kind: UInt8, _ stream: UInt32, _ body: Data = Data()) -> Data {
        let plain = Self.frame(kind, stream, body)
        if resumable {
            txSeq += 1
            unacked.append((txSeq, plain))
            unackedBytes += plain.count
        }
        return plain
    }

    /// Classifies one decrypted frame from the daemon and updates the counters.
    public mutating func incoming(_ plain: Data) -> Incoming {
        guard plain.count >= 5 else { return .invalid }
        let b = [UInt8](plain)
        let kind = b[0]
        let sid = (UInt32(b[1]) << 24) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 8) | UInt32(b[4])
        if kind == Self.frameAck {
            if resumable, b.count >= 13 {
                var acked: UInt64 = 0
                for i in 5..<13 { acked = (acked << 8) | UInt64(b[i]) }
                trim(upTo: acked)
            }
            return .ack
        }
        if resumable {
            rxCount += 1
            sinceAck += 1
        }
        return .frame(kind: kind, stream: sid, body: Data(b[5...]))
    }

    /// Plaintext of an ACK for everything received so far.
    public mutating func ackFrame() -> Data {
        sinceAck = 0
        return Self.frame(Self.frameAck, 0, withUnsafeBytes(of: rxCount.bigEndian) { Data($0) })
    }

    /// Applies the daemon's handshake reply. `resumed` false means the session (if any) is
    /// gone: the caller must end every local stream. `retransmit` are the plaintexts to send
    /// again, in order, before anything new.
    public mutating func accept(reply: [String: Any]) -> (resumed: Bool, retransmit: [Data]) {
        let version = (reply["mux"] as? Int) ?? (reply["mux"] as? NSNumber)?.intValue ?? 1
        guard version >= 2, let sid = reply["session"] as? String else {
            reset()
            sessionID = nil
            resumable = false
            return (false, [])
        }
        let resumed = (reply["resumed"] as? Bool ?? false) && sid == sessionID
        if !resumed { reset() }
        sessionID = sid
        resumable = true
        let hostRx = (reply["rx"] as? NSNumber)?.uint64Value ?? 0
        trim(upTo: hostRx)
        let pending = unacked[head...].map(\.plain)
        retransmitted += pending.count
        return (resumed, pending)
    }

    /// Unacknowledged frames of `streams`, in order, as (kind, stream, body). Used for streams
    /// opened while no link was up: their bytes never left the phone, so when the session turns
    /// out to be gone they are opened again on the new one instead of failing.
    public func pendingFrames(of streams: Set<UInt32>) -> [(kind: UInt8, stream: UInt32, body: Data)] {
        guard !streams.isEmpty else { return [] }
        return unacked[head...].compactMap { entry in
            let b = [UInt8](entry.plain)
            guard b.count >= 5 else { return nil }
            let sid = (UInt32(b[1]) << 24) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 8) | UInt32(b[4])
            guard streams.contains(sid) else { return nil }
            return (b[0], sid, Data(b[5...]))
        }
    }

    /// Forgets the session (daemon restarted, account changed).
    public mutating func forget() {
        reset()
        sessionID = nil
        resumable = false
    }

    private mutating func reset() {
        txSeq = 0
        rxCount = 0
        unacked = []
        head = 0
        unackedBytes = 0
        sinceAck = 0
    }

    private mutating func trim(upTo acked: UInt64) {
        while head < unacked.count, unacked[head].seq <= acked {
            unackedBytes -= unacked[head].plain.count
            head += 1
        }
        if head > 256, head * 2 > unacked.count {
            unacked.removeFirst(head)
            head = 0
        }
    }
}
