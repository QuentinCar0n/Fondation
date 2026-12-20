import Foundation

/// Decisions of the Fondation Connect tunnel that depend only on time and state, kept apart
/// from the sockets so they are unit tested (`RelayLinkPolicyTests`).
///
/// The main trap is iOS suspension: a suspended app runs no timer, so when it wakes, the
/// keepalive timer fires late and "nothing received for 4 minutes" says nothing about the link.
/// The old rule ("no frame for 25 s: the link is dead, drop it and back off") turned every
/// return from the background into a drop plus a 0.3 s backoff, and a probe waited up to 10 s.
public enum RelayLinkPolicy {
    public enum ProbeReason: String, Sendable {
        /// The periodic keepalive timer, on time.
        case keepalive
        /// The keepalive timer fired much later than scheduled: the app was suspended.
        case wake
        /// The app came back to the foreground.
        case resume
        /// The network path changed without changing interface.
        case path
    }

    public enum ProbeAction: Equatable, Sendable {
        /// Send a ping. `deadline`: reconnect when nothing comes back within it (nil: rely on
        /// the next keepalive tick).
        case ping(deadline: TimeInterval?)
        /// The link is certainly gone: open a new one at once (the mux session resumes).
        case reconnect(String)
    }

    /// The daemon closes a silent LAN link after 35 s (`cloud_direct::READ_IDLE`).
    public static let directDaemonIdle: TimeInterval = 35
    /// The daemon drops a silent relay socket after 50 s (`cloud_relay::READ_IDLE`).
    public static let relayDaemonIdle: TimeInterval = 50
    /// On the LAN an answer takes milliseconds: a probe after a wake gives up quickly.
    public static let directWakeDeadline: TimeInterval = 1.0
    /// Through the relay (possibly on cellular) an answer can take a second or two.
    public static let relayWakeDeadline: TimeInterval = 3.0
    /// A dead link must be noticed within about 10 s in the foreground: the relay is pinged
    /// every `AccountRelayTunnel.pingEvery` (6 s) and each ping must answer within this.
    public static let relayKeepaliveDeadline: TimeInterval = 4
    /// The direct link sends a keepalive every `AccountRelayTunnel.directPingEvery` (5 s) and
    /// the daemon echoes it: one that does not come back within this means the path is gone.
    public static let directKeepaliveDeadline: TimeInterval = 3
    /// Backstop for a direct link that hears nothing at all (several echoes missed).
    public static let directSilentLimit: TimeInterval = 12
    /// Worst case, in seconds, between a link dying and the tunnel noticing it while the app
    /// is in the foreground (keepalive period plus answer deadline). Kept at 10 s or less.
    public static func worstDetection(direct: Bool, every: TimeInterval) -> TimeInterval {
        every + (direct ? directKeepaliveDeadline : relayKeepaliveDeadline)
    }

    /// A keepalive tick that comes this much later than its period means the app was suspended.
    public static func reason(forTickGap gap: TimeInterval, every: TimeInterval) -> ProbeReason {
        gap > every * 1.8 ? .wake : .keepalive
    }

    /// What to do with a link that is online. `sinceRx`: seconds since the last byte received.
    public static func probe(direct: Bool, reason: ProbeReason, sinceRx: TimeInterval) -> ProbeAction {
        if direct {
            switch reason {
            case .keepalive:
                if sinceRx > directSilentLimit { return .reconnect("Direct link went silent.") }
                return .ping(deadline: directKeepaliveDeadline)
            case .wake, .resume, .path:
                // Past the daemon's idle limit it has closed this link: do not wait for a ping.
                if sinceRx >= directDaemonIdle - 3 { return .reconnect("Direct link expired while the app was suspended.") }
                return .ping(deadline: directWakeDeadline)
            }
        }
        switch reason {
        case .keepalive:
            return .ping(deadline: relayKeepaliveDeadline)
        case .wake, .resume, .path:
            if sinceRx >= relayDaemonIdle - 5 { return .reconnect("Relay link expired while the app was suspended.") }
            return .ping(deadline: relayWakeDeadline)
        }
    }

    /// A suspension at least this long may have cost the app its loopback listening socket:
    /// iOS reclaims listening sockets of suspended apps, often without telling the listener.
    public static let listenerSuspectAfterSuspension: TimeInterval = 30

    /// Whether `resume()` binds the loopback listener again. `sinceRx`: seconds since the link
    /// last received a byte. `suspendedFor`: the longest suspension seen since the last bind
    /// (late keepalive ticks, or the time spent in the background).
    ///
    /// The bug seen on the phone (20 Dec): after 160 s in the background the late keepalive
    /// tick replaced the expired LAN link a few ms before the app became active, so `resume()`
    /// saw a link that had just received bytes and kept a listener iOS had reclaimed. The
    /// tunnel said online, every request of the app was refused, and Retry did not help.
    /// Silence alone is not enough: the suspension decides.
    public static func rebindListenerOnResume(listenerBound: Bool, sinceRx: TimeInterval,
                                              suspendedFor: TimeInterval) -> Bool {
        !listenerBound || sinceRx > listenerSuspectAfterSuspension || suspendedFor >= listenerSuspectAfterSuspension
    }

    /// Requests of the app failing to reach the loopback listener while the link is online: the
    /// listener is dead (see `rebindListenerOnResume`). The tunnel binds it again from the
    /// first such failure, at most once per this interval.
    public static let listenerRepairInterval: TimeInterval = 10

    public static func repairsListener(linkOnline: Bool, sinceLastRepair: TimeInterval?) -> Bool {
        linkOnline && (sinceLastRepair ?? .infinity) >= listenerRepairInterval
    }

    /// Consecutive failed attempts after which the tunnel reports `.failed` (the app shows
    /// "Reconnecting" or "Offline"). Before that it reports `.connecting`: a drop that the next
    /// attempt (0.3 s, then 1 s) repairs must never flash an error.
    public static let failuresBeforeOffline = 3

    /// Whether a drop is shown as a failure (true) or as a reconnect in progress (false).
    public static func showsFailure(consecutiveFailures: Int, networkAvailable: Bool) -> Bool {
        !networkAvailable || consecutiveFailures >= failuresBeforeOffline
    }

    /// A link online this long that drops is replaced with no backoff (the session resumes).
    public static let stableLinkSeconds: TimeInterval = 5

    /// How long the tunnel waits for the LAN path before it also starts the relay. On the
    /// same Wi-Fi the direct link is up in ~40 ms; elsewhere the relay no longer waits out the
    /// full 1.5 s direct timeout per address.
    public static let relayRaceDelay: TimeInterval = 0.25
}

/// One link attempt can run the LAN path and the relay at once, but only one of them may run
/// the Noise handshake at a time: the daemon attaches the mux session to whichever link
/// finishes a handshake, so a second handshake on the losing path would steal the session
/// from the winner. The first path to ask runs it; the other waits. If the handshake fails the
/// waiter gets its turn; if it succeeds the waiter is told to give up.
public final class HandshakeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var finished = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    public init() {}

    /// True when the caller must run its handshake now; false when another path already
    /// succeeded or the attempt was abandoned.
    public func acquire() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if finished {
                lock.unlock()
                cont.resume(returning: false)
            } else if !held {
                held = true
                lock.unlock()
                cont.resume(returning: true)
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }

    /// Ends the holder's turn. Success closes the gate for everyone; failure hands it on.
    public func release(success: Bool) {
        lock.lock()
        if success || finished {
            finished = true
            held = false
            let w = waiters
            waiters = []
            lock.unlock()
            for c in w { c.resume(returning: false) }
            return
        }
        if waiters.isEmpty {
            held = false
            lock.unlock()
            return
        }
        let next = waiters.removeFirst()
        lock.unlock()
        next.resume(returning: true)
    }

    /// The attempt is over (timeout, newer attempt, stop): every waiter gives up.
    public func close() { release(success: true) }

    public var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
}
