import CryptoKit
import Foundation
import Network
import os

/// A device's end of Fondation Connect: one Noise_IK channel to the daemon, carried by the
/// cloud relay (WebSocket) or, on the same network, by a direct TCP link to the Mac, and a
/// loopback listener whose TCP streams are multiplexed into that channel. The rest of the app
/// talks to `http://127.0.0.1:<port>` as if the daemon were local.
///
/// Reliability:
/// - mux v2 (`RelayMuxState`): frames are sequenced and acknowledged, so a new channel resumes
///   the session and every stream (HTTP, SSE, WebSockets, uploads) survives a dropped link
///   with no gap and no duplicate.
/// - The link keeps itself alive: relay pings every 6 s, direct keepalives every 5 s (a dead
///   link is noticed within 10 s in the foreground, `RelayLinkPolicy.worstDetection`), a
///   short backoff (1 to 8 s) after a drop, an immediate reconnect when the network path
///   changes (Wi-Fi to cellular and back, via `NWPathMonitor`), and `resume()` re-checks
///   everything when the app returns to the foreground. A keepalive that fires late (the app
///   was suspended) is a wake, not a silent link (`RelayLinkPolicy`).
/// - LAN fast path: the daemon advertises its LAN addresses inside the Noise channel; the next
///   connection tries them first and starts the relay 250 ms later if the LAN has not answered
///   yet. Only one path runs the Noise handshake at a time (`HandshakeGate`). While on the
///   relay with Wi-Fi up, the LAN path is re-checked every minute and taken when it answers.
/// - Streams opened while no link was up are opened again on a new session when the old one
///   expired, so a request made while the app wakes never fails.
/// - Every link attempt has a generation number, so a late callback of an abandoned attempt
///   can never overwrite the state of the current one.
public final class AccountRelayTunnel: @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, connecting, online
        case approvalRequired(code: String, host: String)
        case failed(String)
    }

    /// Which path carries the channel right now.
    public enum LinkKind: String, Sendable { case none, relay, direct }

    public struct Target: Sendable {
        public var relayBase: URL   // https://account... (ws(s) is derived)
        public var hostID: String
        public var hostNoisePub: Data
        public var hostName: String
        public init(relayBase: URL, hostID: String, hostNoisePub: Data, hostName: String) {
            self.relayBase = relayBase; self.hostID = hostID; self.hostNoisePub = hostNoisePub; self.hostName = hostName
        }
    }

    /// Keepalive and recovery timings. The relay pings every 30 s and drops a socket after
    /// 90 s of silence; Azure's ingress drops idle TCP after 240 s. The client pings far more
    /// often than either needs, so that a dead link (Wi-Fi gone, NAT mapping lost, relay
    /// redeployed) is noticed within 10 s instead of 30 s. Timers do not run while iOS has the
    /// app suspended, so this costs nothing in the background. Deadlines and wake rules:
    /// `RelayLinkPolicy`.
    static let pingEvery: TimeInterval = 6
    static let loginTimeout: TimeInterval = 15
    static let maxBackoff: TimeInterval = 8
    static let directTimeout: TimeInterval = 1.5
    static let directPingEvery: TimeInterval = 5
    static let ackDelay: TimeInterval = 0.15

    private enum Link {
        case relay(URLSessionWebSocketTask)
        case direct(NWConnection)
    }

    private let q = DispatchQueue(label: "fondation.relay.tunnel")
    private let lq = DispatchQueue(label: "fondation.relay.tunnel.listener")
    private let target: Target
    private let keys: AccountDeviceKeys
    private let accessToken: @Sendable () async -> String?
    private let session: URLSession
    private var listener: NWListener?
    private var link: Link?
    private var send: NoiseCipher?
    private var receive: NoiseCipher?
    private var mux = RelayMuxState()
    private var streams: [UInt32: NWConnection] = [:]
    /// Streams whose reader paused because too much is unacknowledged.
    private var parked: [UInt32: NWConnection] = [:]
    private var waiting: [NWConnection] = []
    private var nextStream: UInt32 = 1
    private var phaseHandler: (@Sendable (Phase) -> Void)?
    private var stateHandler: (@Sendable (Phase, LinkKind) -> Void)?
    /// Bumped by every `connect()`: callbacks of older attempts are ignored.
    private var generation = 0
    private var stopped = false
    private var backoff = ReconnectBackoff(base: 1, cap: AccountRelayTunnel.maxBackoff, firstRetry: 0.3, hostOfflineCap: 2)
    private var retry: DispatchWorkItem?
    private var pinger: DispatchSourceTimer?
    private var ackPending = false
    private var lastRx = Date()
    private var pongs = 0
    private var pathMonitor: NWPathMonitor?
    private var path: PathInfo?
    private var directInfo: DirectInfo?
    private var connectStarted = Date()
    /// Handshake turn of the current attempt (LAN and relay may both be under way).
    private var gate: HandshakeGate?
    /// Relay socket of the current attempt, before its handshake made it the link.
    private var pendingRelay: URLSessionWebSocketTask?
    private var relayStarted = false
    private var directPending = false
    private var relayPending = false
    /// Last reason a path of the current attempt gave up, reported if both do.
    private var attemptError: (msg: String, hostOffline: Bool)?
    /// When a link that had been online for a while dropped (see `ReconnectBackoff.restartAware`).
    private var stableLinkLostAt: Date?
    /// When the keepalive timer last fired: a much larger gap means the app was suspended.
    private var lastTick = Date()
    /// Streams attached while no link was up (their bytes never left the phone).
    private var deferred: Set<UInt32> = []
    /// Last failed LAN handshake: the relay-to-LAN upgrade skips a LAN path that refuses us.
    private var directHandshakeFailedAt: Date?
    private var upgradeTimer: DispatchSourceTimer?
    /// When the current link went online.
    private var onlineAt: Date?
    /// Longest suspension seen (late keepalive tick) since the listener was last bound.
    private var longestSuspension: TimeInterval = 0
    /// When the app went to the background (`suspend()`), cleared by `resume()`.
    private var backgroundedAt: Date?
    /// Last listener repair asked by the app (`repair`), to space them out.
    private var lastRepair: Date?

    private struct PathInfo: Equatable {
        var satisfied: Bool
        var wifi: Bool
        var cellular: Bool
        var other: Bool
    }

    private struct DirectInfo: Codable, Equatable {
        var port: UInt16
        var addrs: [String]
    }

    public private(set) var port: UInt16 = 0
    public private(set) var phase: Phase = .idle {
        didSet {
            let p = phase, k = linkKind, h = phaseHandler, sh = stateHandler
            DispatchQueue.main.async { h?(p); sh?(p, k) }
            if p == .online, oldValue != .online {
                NotificationCenter.default.post(name: .fondationTransportOnline, object: nil, userInfo: ["port": port])
            }
        }
    }
    public private(set) var linkKind: LinkKind = .none
    public private(set) var bytesIn = 0
    public private(set) var bytesOut = 0
    /// Number of link attempts (1 = never dropped). Diagnostics only.
    public private(set) var sessionsOpened = 0
    /// Links that resumed the mux session with every stream intact.
    public private(set) var resumes = 0
    /// Time from the start of the last attempt to online, in milliseconds.
    public private(set) var lastConnectMs = 0

    public init(target: Target, keys: AccountDeviceKeys, accessToken: @escaping @Sendable () async -> String?) {
        self.target = target
        self.keys = keys
        self.accessToken = accessToken
        let cfg = URLSessionConfiguration.default
        // A relay socket is long-lived: no request timeout may cut it while it is quiet. The
        // connect and login phases have their own deadline (`loginTimeout`).
        cfg.timeoutIntervalForRequest = 7 * 24 * 3600
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
        if let d = UserDefaults.standard.data(forKey: Self.directKey(target.hostID)) {
            directInfo = FondationLog.attempt(.persistence, "relay.direct_info.read") { try JSONDecoder().decode(DirectInfo.self, from: d) }
        }
    }

    public var localBaseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    public func onPhase(_ h: @escaping @Sendable (Phase) -> Void) { q.async { self.phaseHandler = h } }

    /// Phase and the path that carries it (relay or LAN direct), on the main queue.
    public func onState(_ h: @escaping @Sendable (Phase, LinkKind) -> Void) { q.async { self.stateHandler = h } }

    /// A stable port per host so the app's per-URL cache survives relaunches.
    public static func preferredPort(for hostID: String) -> UInt16 {
        let h = Array(SHA256.hash(data: Data(hostID.utf8)))
        let v = (UInt16(h[0]) << 8) | UInt16(h[1])
        return 47000 + v % 8000
    }

    private static func directKey(_ hostID: String) -> String { "fondation.relay.direct.\(hostID)" }

    /// Binds the loopback listener (fallback: any free port) and starts the link.
    public func start() throws {
        try q.sync {
            stopped = false
            try bindListener(fallbackToAnyPort: true)
            startPathMonitor()
            connect()
        }
    }

    public func stop() {
        q.async {
            self.stopped = true
            self.retry?.cancel()
            self.retry = nil
            self.pinger?.cancel()
            self.pinger = nil
            self.pathMonitor?.cancel()
            self.pathMonitor = nil
            self.generation += 1
            self.closeLink()
            self.listener?.cancel()
            self.listener = nil
            self.dropStreams()
            self.mux.forget()
            for c in self.waiting { c.cancel() }
            self.waiting = []
            self.phase = .idle
        }
    }

    /// Reconnects now (after approval, or on demand).
    public func reconnect() { q.async { guard !self.stopped else { return }; self.backoff.reset(); self.connect() } }

    /// The app went to the background: `resume()` measures the suspension from here.
    public func suspend() { q.async { self.backgroundedAt = Date() } }

    /// The app could not reach this tunnel. `reconnect` (Retry): bind the loopback listener
    /// again and open a new link now (the mux session resumes, streams survive). Without it
    /// (requests refused while the link is online): bind the listener again, at most once per
    /// `RelayLinkPolicy.listenerRepairInterval`. Either way the app recovers without a relaunch.
    public func repair(reconnect: Bool) {
        q.async {
            guard !self.stopped else { return }
            if !reconnect {
                let since = self.lastRepair.map { Date().timeIntervalSince($0) }
                guard RelayLinkPolicy.repairsListener(linkOnline: self.phase == .online, sinceLastRepair: since) else { return }
            }
            self.lastRepair = Date()
            self.log("repair reconnect=\(reconnect) phase=\(self.phase) link=\(self.linkKind.rawValue)")
            FondationLog.attempt(.network, "relay.listener.rebind_on_repair") { try self.bindListener(fallbackToAnyPort: false) }
            if reconnect {
                self.backoff.reset()
                self.connect()
            }
        }
    }

    /// The app came back to the foreground: rebind the listener if iOS killed it, and make
    /// sure the link is alive (a quick ping), reconnecting at once if it is not.
    public func resume() {
        q.async {
            guard !self.stopped else { return }
            self.log("resume phase=\(self.phase) link=\(self.linkKind.rawValue) silent=\(Int(Date().timeIntervalSince(self.lastRx) * 1000)) ms")
            // After a long suspension iOS may have reclaimed the listening socket without telling
            // the listener (15 Dec: tunnel online in 0.8 s, yet no request from the app reached
            // it for 28 min). Binding the same port again is cheap and keeps open streams.
            // The suspension is measured apart from the link: a late keepalive tick can replace
            // an expired link just before this runs, and then the link looks fresh (20 Dec).
            let silent = Date().timeIntervalSince(self.lastRx)
            let background = self.backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
            let suspendedFor = max(self.longestSuspension, background)
            self.backgroundedAt = nil
            if RelayLinkPolicy.rebindListenerOnResume(listenerBound: self.listener != nil, sinceRx: silent, suspendedFor: suspendedFor) {
                self.log("listener rebind on resume (suspended \(Int(suspendedFor)) s, silent \(Int(silent)) s)")
                FondationLog.attempt(.network, "relay.listener.rebind_on_resume") { try self.bindListener(fallbackToAnyPort: false) }
            }
            switch self.phase {
            case .online:
                self.probe(.resume)
            case .connecting:
                // Waiting out a backoff, or an attempt that started before the suspension and
                // may hang on a dead socket: start over now.
                if self.retry != nil || Date().timeIntervalSince(self.connectStarted) > 2 { self.backoff.reset(); self.connect() }
            default:
                self.backoff.reset()
                self.connect()
            }
        }
    }

    // MARK: Network path

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] p in
            let info = PathInfo(
                satisfied: p.status == .satisfied,
                wifi: p.usesInterfaceType(.wifi) || p.usesInterfaceType(.wiredEthernet),
                cellular: p.usesInterfaceType(.cellular),
                other: p.usesInterfaceType(.other)
            )
            self?.q.async { self?.onPath(info) }
        }
        pathMonitor = m
        m.start(queue: lq)
    }

    /// Reacts to a network change before the old socket times out: a socket bound to the
    /// previous interface is dead, so reconnect at once (the mux session resumes).
    private func onPath(_ now: PathInfo) {
        let prev = path
        path = now
        guard let prev, !stopped, now != prev else { return }
        log("path satisfied=\(now.satisfied) wifi=\(now.wifi) cell=\(now.cellular) other=\(now.other)")
        guard now.satisfied else { return }
        let interfaceChanged = prev.wifi != now.wifi || prev.cellular != now.cellular || !prev.satisfied
        switch phase {
        case .online:
            if interfaceChanged || (linkKind == .relay && now.wifi && directInfo != nil) {
                backoff.reset()
                connect()
            } else {
                probe(.path)
            }
        case .idle:
            break
        default:
            backoff.reset()
            connect()
        }
    }

    // MARK: Listener

    /// Must run on `q`. Keeps the same port across rebinds so the app's URL stays valid.
    /// Listener callbacks run on their own queue, so waiting here for `.ready` is safe.
    private func bindListener(fallbackToAnyPort: Bool) throws {
        listener?.cancel()
        listener = nil
        longestSuspension = 0
        let wanted = port != 0 ? port : Self.preferredPort(for: target.hostID)
        func make(_ p: NWEndpoint.Port) throws -> NWListener {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: p)
            params.allowLocalEndpointReuse = true
            return try NWListener(using: params)
        }
        let l: NWListener
        if let bound = try? make(NWEndpoint.Port(rawValue: wanted)!) {
            l = bound
        } else if fallbackToAnyPort {
            l = try make(.any)
        } else {
            scheduleListenerRebind()
            return
        }
        let ready = DispatchSemaphore(value: 0)
        let bound = BoundPort()
        l.stateUpdateHandler = { [weak self, weak l] st in
            switch st {
            case .ready:
                bound.value = l?.port?.rawValue ?? 0
                ready.signal()
            case .failed(let e):
                ready.signal()
                self?.listenerLost(l, "failed: \(e)")
            case .waiting(let e):
                // A reclaimed socket can also leave the listener waiting instead of failed: the
                // port then refuses the app's requests while the tunnel itself is online.
                self?.listenerLost(l, "waiting: \(e)")
            case .cancelled:
                self?.listenerLost(l, "cancelled")
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.q.async { self?.accept(c) } }
        listener = l
        l.start(queue: lq)
        _ = ready.wait(timeout: .now() + 3)
        if bound.value != 0 {
            if port != 0 && bound.value != port { log("listener moved \(port) -> \(bound.value)") }
            port = bound.value
            log("listener ready on \(port)")
        }
    }

    private final class BoundPort: @unchecked Sendable { var value: UInt16 = 0 }

    /// The current listener stopped accepting (iOS reclaims listening sockets of suspended
    /// apps): bind the same port again. A listener this tunnel replaced or stopped is ignored.
    private func listenerLost(_ l: NWListener?, _ why: String) {
        q.async {
            guard let l, self.listener === l, !self.stopped else { return }
            self.log("listener \(why)")
            self.listener = nil
            l.cancel()
            self.scheduleListenerRebind()
        }
    }

    private func scheduleListenerRebind() {
        q.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !self.stopped, self.listener == nil else { return }
            FondationLog.attempt(.network, "relay.listener.rebind") { try self.bindListener(fallbackToAnyPort: false) }
        }
    }

    // MARK: Link lifecycle

    private func closeLink() {
        pinger?.cancel()
        pinger = nil
        upgradeTimer?.cancel()
        upgradeTimer = nil
        gate?.close()
        gate = nil
        pendingRelay?.cancel(with: .goingAway, reason: nil)
        pendingRelay = nil
        switch link {
        case .relay(let t): t.cancel(with: .goingAway, reason: nil)
        case .direct(let c): c.cancel()
        case nil: break
        }
        link = nil
        linkKind = .none
        send = nil
        receive = nil
    }

    /// Direct addresses worth trying on the current path: LAN ones on Wi-Fi or Ethernet,
    /// tailnet ones (100.64/10) when a VPN interface is up.
    private func directCandidates() -> [(String, UInt16)] {
        guard let d = directInfo, d.port != 0 else { return [] }
        let p = path ?? PathInfo(satisfied: true, wifi: true, cellular: false, other: false)
        return d.addrs.filter { a in
            a.hasPrefix("100.") ? p.other : p.wifi
        }.prefix(3).map { ($0, d.port) }
    }

    private func connect() {
        retry?.cancel()
        retry = nil
        generation += 1
        let gen = generation
        closeLink()
        // v1 streams die with their link; v2 streams wait for the session to resume.
        if !mux.resumable { dropStreams() }
        phase = .connecting
        connectStarted = Date()
        sessionsOpened += 1
        let candidates = directCandidates()
        let g = HandshakeGate()
        gate = g
        relayStarted = false
        relayPending = false
        directPending = !candidates.isEmpty
        attemptError = nil
        log("connect gen=\(gen) attempt#\(sessionsOpened) direct=\(candidates.count) session=\(mux.sessionID != nil) unacked=\(mux.unackedFrames)")
        if candidates.isEmpty {
            startRelay(gen, g)
        } else {
            Task {
                for (host, port) in candidates {
                    guard self.isCurrent(gen) else { return }
                    switch await self.tryDirect(host: host, port: port, gen, g) {
                    case .online, .superseded: return
                    case .unreachable: continue
                    }
                }
                self.q.async { self.pathFinished(gen, direct: true, error: nil) }
            }
            // Race: the relay starts too unless the LAN answered first (it takes ~40 ms at home).
            q.asyncAfter(deadline: .now() + RelayLinkPolicy.relayRaceDelay) { [weak self] in
                guard let self, self.generation == gen, self.link == nil, !self.stopped else { return }
                self.startRelay(gen, g)
            }
        }
        q.asyncAfter(deadline: .now() + Self.loginTimeout + 2) { [weak self] in
            guard let self, self.generation == gen, self.phase == .connecting else { return }
            self.drop(gen, "Relay login timed out.")
        }
    }

    private func isCurrent(_ gen: Int) -> Bool { q.sync { gen == generation && !stopped } }

    /// Starts the relay path of attempt `gen` (once).
    private func startRelay(_ gen: Int, _ g: HandshakeGate) {
        guard gen == generation, !stopped, !relayStarted, link == nil else { return }
        relayStarted = true
        relayPending = true
        connectRelay(gen, g)
    }

    /// One path of attempt `gen` gave up before going online. The attempt fails only when
    /// both did; a LAN path that fails first starts the relay at once.
    private func pathFinished(_ gen: Int, direct: Bool, error: String?, hostOffline: Bool = false) {
        guard gen == generation, !stopped, link == nil else { return }
        if direct { directPending = false } else { relayPending = false }
        if let error { attemptError = (error, hostOffline) }
        if direct && !relayStarted, let g = gate {
            startRelay(gen, g)
            return
        }
        guard !directPending && !relayPending else { return }
        let e = attemptError ?? ("\(target.hostName) is not reachable right now.", false)
        drop(gen, e.msg, hostOffline: e.hostOffline)
    }

    /// Ends link `gen` (if still current) and schedules the next attempt.
    private func drop(_ gen: Int, _ msg: String, retryAfter: TimeInterval? = nil, hostOffline: Bool = false) {
        guard gen == generation, !stopped else { return }
        log("drop gen=\(gen) link=\(linkKind.rawValue): \(msg)")
        // A link that worked for a while and then died (the Mac closed it while the app was
        // suspended, a daemon restart) is replaced at once: the session resumes. Only a link
        // that dies right after coming up waits out the backoff, so it cannot spin.
        let stable = onlineAt.map { Date().timeIntervalSince($0) >= RelayLinkPolicy.stableLinkSeconds } ?? false
        if stable { stableLinkLostAt = Date(); backoff.reset() }
        onlineAt = nil
        generation += 1
        closeLink()
        if !mux.resumable { dropStreams() }
        // The first retry after a working link is almost immediate: the session resumes. A Mac
        // that is restarting or waking is retried every ~2 s rather than up to 8 s.
        // Within a few seconds of losing a working link (a daemon restart, typically) the next
        // attempts stay 0.5 s apart: the phone is back right after the Mac's daemon.
        let next = ReconnectBackoff.restartAware(backoff.next(hostOffline: hostOffline),
                                                 sinceLost: stableLinkLostAt.map { Date().timeIntervalSince($0) })
        let delay = retryAfter ?? (stable && backoff.failures == 1 ? 0 : next)
        // A drop the next attempts are likely to repair reads as "connecting", not as an error.
        if case .approvalRequired = phase {} else {
            let failed = RelayLinkPolicy.showsFailure(consecutiveFailures: backoff.failures, networkAvailable: path?.satisfied ?? true)
            phase = failed ? .failed(msg) : .connecting
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.connect()
        }
        retry = item
        q.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func fail(_ gen: Int, _ msg: String, hostOffline: Bool = false) { q.async { self.drop(gen, msg, hostOffline: hostOffline) } }

    // MARK: Handshake (shared by both paths)

    private struct HandshakeResult: @unchecked Sendable {
        var info: [String: Any]
        var send: NoiseCipher
        var receive: NoiseCipher
    }

    private func handshake(sendRaw: (Data) async throws -> Void, recvRaw: () async throws -> Data) async throws -> HandshakeResult {
        let prologue = Data("fondation-relay/1\n\(target.hostID)\n\(keys.deviceID)".utf8)
        var hs = try NoiseIKInitiator(staticKey: keys.noise, remoteStatic: target.hostNoisePub, prologue: prologue)
        let hello = q.sync { mux.hello }
        let m1 = try hs.writeMessage1(payload: try JSONSerialization.data(withJSONObject: hello))
        try await sendRaw(m1)
        let m2 = try await recvRaw()
        let (payload, s, r) = try hs.readMessage2(m2)
        let info = (try? JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
        return HandshakeResult(info: info, send: s, receive: r)
    }

    /// Handshake done on `newLink`: resume (or restart) the mux session and go online.
    private func online(_ newLink: Link, _ gen: Int, _ hs: HandshakeResult) {
        q.async {
            guard gen == self.generation, !self.stopped else {
                switch newLink {
                case .relay(let t): t.cancel(with: .goingAway, reason: nil)
                case .direct(let c): c.cancel()
                }
                return
            }
            if hs.info["status"] as? String == "approval_required" {
                let code = hs.info["code"] as? String ?? ""
                let host = hs.info["host"] as? String ?? self.target.hostName
                self.link = newLink
                self.phase = .approvalRequired(code: code, host: host)
                // Ask again every few seconds: the Mac may approve at any moment.
                self.drop(gen, "Waiting for approval on \(host).", retryAfter: 5)
                return
            }
            self.link = newLink
            switch newLink {
            case .relay(let t):
                if self.pendingRelay === t { self.pendingRelay = nil }
            case .direct:
                // The LAN won: a relay login still under way is no longer needed.
                self.pendingRelay?.cancel(with: .goingAway, reason: nil)
                self.pendingRelay = nil
            }
            self.send = hs.send
            self.receive = hs.receive
            if let d = hs.info["direct"] as? [String: Any], let p = (d["port"] as? NSNumber)?.uint16Value,
               let addrs = d["addrs"] as? [String] {
                let info = DirectInfo(port: p, addrs: addrs)
                if info != self.directInfo {
                    self.directInfo = info
                    if let data = FondationLog.attempt(.persistence, "relay.direct_info.write", { try JSONEncoder().encode(info) }) {
                        UserDefaults.standard.set(data, forKey: Self.directKey(self.target.hostID))
                    }
                }
            }
            let hadSession = self.mux.sessionID != nil
            // Streams opened while no link was up never reached the daemon: if the session is
            // gone they are opened again on the new one (read before `accept` forgets them).
            let pendingReplay = self.mux.pendingFrames(of: self.deferred.filter { self.streams[$0] != nil })
            let (resumed, retransmit) = self.mux.accept(reply: hs.info)
            var replay: [(kind: UInt8, stream: UInt32, body: Data)] = []
            if resumed {
                self.resumes += 1
            } else if hadSession || !self.mux.resumable {
                // The daemon no longer knows the session (it expired or the daemon restarted):
                // streams it had seen end and the app reconnects them.
                let reopened = self.mux.resumable
                    ? Set(pendingReplay.filter { $0.kind == RelayMuxState.frameOpen }.map(\.stream)) : []
                replay = pendingReplay.filter { reopened.contains($0.stream) }
                self.dropStreams(except: reopened)
            }
            self.deferred = []
            for p in retransmit { self.seal(p) }
            // No backoff reset here: a link that dies right after coming up kept retrying every
            // 0.3 s. `drop` resets it once the link has been stable (`stableLinkSeconds`).
            self.linkKind = { if case .direct = newLink { return .direct } else { return .relay } }()
            self.lastConnectMs = Int(Date().timeIntervalSince(self.connectStarted) * 1000)
            self.phase = .online
            self.onlineAt = Date()
            self.lastRx = Date()
            for f in replay { self.sendFrame(f.kind, f.stream, f.body) }
            self.log("online gen=\(gen) link=\(self.linkKind.rawValue) mux=\(self.mux.resumable ? 2 : 1) resumed=\(resumed) retransmit=\(retransmit.count) reopened=\(Set(replay.map(\.stream)).count) in \(self.lastConnectMs) ms")
            let pending = self.waiting
            self.waiting = []
            for c in pending { self.attach(c) }
            self.unpark()
            switch newLink {
            case .relay(let t): self.readLoop(t, gen)
            case .direct(let c): self.readDirect(c, gen)
            }
            self.startPinger(gen)
            if case .relay = newLink { self.scheduleDirectUpgrade(gen) }
        }
    }

    // MARK: Relay to LAN upgrade

    /// On the relay with LAN addresses known: check now and then whether the Mac answers on
    /// the LAN (TCP only, no handshake), and move there when it does. The move is an ordinary
    /// reconnect: the session resumes and no stream notices.
    private func scheduleDirectUpgrade(_ gen: Int) {
        upgradeTimer?.cancel()
        upgradeTimer = nil
        guard !directCandidates().isEmpty else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 15, repeating: 60)
        t.setEventHandler { [weak self] in self?.checkDirectUpgrade(gen) }
        t.resume()
        upgradeTimer = t
    }

    private func checkDirectUpgrade(_ gen: Int) {
        guard gen == generation, phase == .online, linkKind == .relay, !stopped,
              let (host, port) = directCandidates().first, let p = NWEndpoint.Port(rawValue: port) else { return }
        if let f = directHandshakeFailedAt, Date().timeIntervalSince(f) < 600 { return }
        let params = NWParameters.tcp
        if !host.hasPrefix("100.") { params.prohibitedInterfaceTypes = [.cellular] }
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: params)
        let once = Once()
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready:
                guard once.claim() else { return }
                c.cancel()
                self?.q.async {
                    guard let self, gen == self.generation, self.phase == .online, self.linkKind == .relay else { return }
                    self.log("LAN path \(host):\(port) answers: leaving the relay")
                    self.backoff.reset()
                    self.connect()
                }
            case .failed, .waiting:
                if once.claim() { c.cancel() }
            default:
                break
            }
        }
        c.start(queue: lq)
        lq.asyncAfter(deadline: .now() + Self.directTimeout) { if once.claim() { c.cancel() } }
    }

    // MARK: Relay path

    private func connectRelay(_ gen: Int, _ g: HandshakeGate) {
        var comps = URLComponents(url: target.relayBase.appendingPathComponent("v1/relay/connect"), resolvingAgainstBaseURL: false)!
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.queryItems = [URLQueryItem(name: "host", value: target.hostID)]
        let task = session.webSocketTask(with: comps.url!)
        task.maximumMessageSize = 1 << 20
        pendingRelay = task
        task.resume()
        Task { await self.loginRelay(task, gen, g) }
    }

    /// The relay path of attempt `gen` gave up before its handshake.
    private func relayFailed(_ task: URLSessionWebSocketTask, _ gen: Int, _ msg: String, hostOffline: Bool = false) {
        task.cancel(with: .goingAway, reason: nil)
        q.async {
            if self.pendingRelay === task { self.pendingRelay = nil }
            self.pathFinished(gen, direct: false, error: msg, hostOffline: hostOffline)
        }
    }

    private func loginRelay(_ task: URLSessionWebSocketTask, _ gen: Int, _ g: HandshakeGate) async {
        var holdsGate = false
        do {
            guard case .string(let s) = try await task.receive(),
                  let ch = try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                  let nonceS = ch["nonce"] as? String, let nonce = AccountB64.decode(nonceS) else { return relayFailed(task, gen, "Relay login failed.") }
            guard let token = await accessToken() else { return relayFailed(task, gen, "The Fondation Connect session is unavailable.") }
            let sig = keys.sign(AccountCerts.proofOfPossession(purpose: "relay-device", id: keys.deviceID, nonce: nonce))
            let auth = try JSONSerialization.data(withJSONObject: ["type": "auth", "token": token, "sig": AccountB64.encode(sig)])
            try await task.send(.string(String(decoding: auth, as: UTF8.self)))
            guard case .string(let r) = try await task.receive() else { return relayFailed(task, gen, "Relay login failed.") }
            if !r.contains("\"ready\"") {
                log("relay refused: \(r)")
                let offline = r.contains("host_offline")
                return relayFailed(task, gen, offline ? "\(target.hostName) is not reachable right now." : "The relay refused this device.", hostOffline: offline)
            }
            // The LAN path may be in its handshake: wait for its outcome rather than start a
            // second one that would take the session away from it.
            guard await g.acquire() else {
                task.cancel(with: .goingAway, reason: nil)
                return
            }
            holdsGate = true
            guard isCurrent(gen) else {
                g.release(success: false)
                task.cancel(with: .goingAway, reason: nil)
                return
            }
            let hs = try await handshake(
                sendRaw: { try await task.send(.data($0)) },
                recvRaw: {
                    guard case .data(let m2) = try await task.receive() else { throw URLError(.badServerResponse) }
                    return m2
                })
            g.release(success: true)
            online(.relay(task), gen, hs)
        } catch {
            if holdsGate { g.release(success: false) }
            relayFailed(task, gen, "Relay is offline.")
        }
    }

    // MARK: Direct path (same Wi-Fi or tailnet)

    /// Frames on the direct path: u32 big-endian length, then the bytes. Empty = keepalive.
    private static func lengthPrefixed(_ d: Data) -> Data {
        var out = Data(capacity: 4 + d.count)
        withUnsafeBytes(of: UInt32(d.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(d)
        return out
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    private enum DirectOutcome { case online, unreachable, superseded }

    private func tryDirect(host: String, port: UInt16, _ gen: Int, _ g: HandshakeGate) async -> DirectOutcome {
        let params = NWParameters.tcp
        if !host.hasPrefix("100.") { params.prohibitedInterfaceTypes = [.cellular] }
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.connectionTimeout = Int(Self.directTimeout.rounded(.up))
        }
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        let ready: Bool = await withCheckedContinuation { cont in
            let once = Once()
            c.stateUpdateHandler = { st in
                switch st {
                case .ready: if once.claim() { cont.resume(returning: true) }
                case .failed, .cancelled, .waiting: if once.claim() { cont.resume(returning: false) }
                default: break
                }
            }
            c.start(queue: lq)
            lq.asyncAfter(deadline: .now() + Self.directTimeout) { if once.claim() { cont.resume(returning: false) } }
        }
        guard ready, isCurrent(gen) else {
            c.cancel()
            if !ready { log("direct \(host):\(port) unreachable") }
            return ready ? .superseded : .unreachable
        }
        // Only one handshake per attempt: the relay may have reached its turn first.
        guard await g.acquire() else {
            c.cancel()
            return .superseded
        }
        guard isCurrent(gen) else {
            g.release(success: false)
            c.cancel()
            return .superseded
        }
        c.stateUpdateHandler = nil
        do {
            let hello = try JSONSerialization.data(withJSONObject: ["v": 1, "device": keys.deviceID])
            // Cancelling the connection is what ends a stuck send or receive: the timeout alone
            // waited for them, so a silent LAN peer held the handshake gate and the relay forever.
            let hs = try await withTimeout(Self.directTimeout * 2, onTimeout: { c.cancel() }) {
                try await Self.directSend(c, hello)
                return try await self.handshake(
                    sendRaw: { try await Self.directSend(c, $0) },
                    recvRaw: { try await Self.directRecv(c) })
            }
            g.release(success: true)
            log("direct \(host):\(port) handshake ok")
            c.stateUpdateHandler = { [weak self] st in
                if case .failed(let e) = st { self?.fail(gen, "Direct link failed: \(e)") }
            }
            online(.direct(c), gen, hs)
            return .online
        } catch {
            g.release(success: false)
            log("direct \(host):\(port) handshake failed: \(error)")
            q.async { self.directHandshakeFailedAt = Date() }
            c.cancel()
            return .unreachable
        }
    }

    /// Runs `op` for at most `seconds`. A task group waits for every child, so `onTimeout` must
    /// make `op` return (cancel its connection): task cancellation does not reach NWConnection.
    private func withTimeout<T: Sendable>(_ seconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void,
                                          _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { g in
            g.addTask { try await op() }
            g.addTask {
                try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                onTimeout()
                throw URLError(.timedOut)
            }
            let r = try await g.next()!
            g.cancelAll()
            return r
        }
    }

    private static func directSend(_ c: NWConnection, _ d: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c.send(content: lengthPrefixed(d), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    private static func receiveExactly(_ c: NWConnection, _ n: Int) async throws -> Data {
        if n == 0 { return Data() }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            c.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, done, err in
                if let err { cont.resume(throwing: err) }
                else if let data, data.count == n { cont.resume(returning: data) }
                else if done { cont.resume(throwing: URLError(.networkConnectionLost)) }
                else { cont.resume(throwing: URLError(.cannotParseResponse)) }
            }
        }
    }

    private static func directRecv(_ c: NWConnection) async throws -> Data {
        let h = [UInt8](try await receiveExactly(c, 4))
        let n = Int(h[0]) << 24 | Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
        guard n <= 70 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
        return try await receiveExactly(c, n)
    }

    private func readDirect(_ c: NWConnection, _ gen: Int) {
        Task {
            do {
                while true {
                    let f = try await Self.directRecv(c)
                    let current: Bool = q.sync {
                        guard self.generation == gen else { return false }
                        self.lastRx = Date()
                        if !f.isEmpty { self.onCipher(f, gen) }
                        return self.generation == gen
                    }
                    if !current { return }
                }
            } catch {
                fail(gen, "Direct link closed.")
            }
        }
    }

    // MARK: Keepalive

    private func startPinger(_ gen: Int) {
        pinger?.cancel()
        lastRx = Date()
        let every: TimeInterval = linkKind == .direct ? Self.directPingEvery : Self.pingEvery
        lastTick = Date()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + every, repeating: every)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // A suspended app runs no timer: a tick far later than scheduled is a wake.
            let now = Date()
            let gap = now.timeIntervalSince(self.lastTick)
            self.lastTick = now
            let reason = RelayLinkPolicy.reason(forTickGap: gap, every: every)
            if reason == .wake { self.longestSuspension = max(self.longestSuspension, gap) }
            self.probe(reason)
        }
        t.resume()
        pinger = t
    }

    /// Checks the link (`RelayLinkPolicy.probe`). A link that does not answer in time is
    /// replaced at once: the mux session resumes on the new one, so nothing is lost. Runs on q.
    private func probe(_ reason: RelayLinkPolicy.ProbeReason) {
        guard phase == .online, let link else { return }
        let gen = generation
        let direct: Bool = { if case .direct = link { return true } else { return false } }()
        let silent = Date().timeIntervalSince(lastRx)
        switch RelayLinkPolicy.probe(direct: direct, reason: reason, sinceRx: silent) {
        case .reconnect(let why):
            drop(gen, "\(why) (\(reason.rawValue), silent \(Int(silent)) s)", retryAfter: 0)
        case .ping(let deadline):
            let sentAt = Date()
            switch link {
            case .direct(let c):
                c.send(content: Self.lengthPrefixed(Data()), completion: .contentProcessed { [weak self] err in
                    if let err { self?.fail(gen, "Direct ping failed: \(err)") }
                })
            case .relay(let task):
                task.sendPing { [weak self] err in
                    guard let self else { return }
                    self.q.async {
                        guard self.generation == gen else { return }
                        if let err { return self.drop(gen, "Relay ping failed (\(reason.rawValue)): \(err.localizedDescription)", retryAfter: 0) }
                        self.lastRx = Date()
                        if reason != .keepalive || self.pongs % 10 == 0 {
                            self.log("pong (\(reason.rawValue)) in \(Int(Date().timeIntervalSince(sentAt) * 1000)) ms in=\(self.bytesIn) out=\(self.bytesOut) unacked=\(self.mux.unackedFrames)")
                        }
                        self.pongs += 1
                    }
                }
            }
            if let deadline {
                q.asyncAfter(deadline: .now() + deadline) { [weak self] in
                    guard let self, self.generation == gen, self.lastRx < sentAt else { return }
                    self.drop(gen, "\(direct ? "Direct link" : "Relay") did not answer within \(Int(deadline * 1000)) ms (\(reason.rawValue)).", retryAfter: 0)
                }
            }
        }
    }

    private func readLoop(_ task: URLSessionWebSocketTask, _ gen: Int) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.q.async {
                guard self.generation == gen, case .relay(let cur) = self.link, cur === task else { return }
                switch result {
                case .failure(let e):
                    self.drop(gen, "Relay is offline. (\(e.localizedDescription))")
                case .success(.data(let d)):
                    self.lastRx = Date()
                    self.onCipher(d, gen)
                    if self.generation == gen { self.readLoop(task, gen) }
                case .success(.string(let s)):
                    // Relay notices after login: the host went away, or a rate limit.
                    self.log("relay notice: \(s)")
                    if s.contains("host_offline") || s.contains("rate_limited") {
                        let offline = s.contains("host_offline")
                        self.drop(gen, offline ? "\(self.target.hostName) is not reachable right now." : "Relay rate limit.", hostOffline: offline)
                    } else {
                        self.readLoop(task, gen)
                    }
                case .success:
                    self.readLoop(task, gen)
                }
            }
        }
    }

    // MARK: Streams

    private func dropStreams(except keep: Set<UInt32> = []) {
        for (sid, c) in streams where !keep.contains(sid) { c.cancel() }
        streams = streams.filter { keep.contains($0.key) }
        parked = parked.filter { keep.contains($0.key) }
        deferred = deferred.intersection(keep)
    }

    private func onCipher(_ d: Data, _ gen: Int) {
        guard var r = receive,
              let plain = FondationLog.attempt(.network, "relay.decrypt", { try r.decrypt(d) }) else {
            drop(gen, "The secure channel closed.")
            return
        }
        receive = r
        bytesIn += d.count
        switch mux.incoming(plain) {
        case .invalid:
            drop(gen, "The secure channel closed.")
        case .ack:
            unpark()
        case .frame(let kind, let sid, let body):
            switch kind {
            case RelayMuxState.frameData:
                streams[sid]?.send(content: body, completion: .contentProcessed { _ in })
            case RelayMuxState.frameClose:
                parked.removeValue(forKey: sid)
                if let c = streams.removeValue(forKey: sid) { c.send(content: nil, isComplete: true, completion: .contentProcessed { _ in c.cancel() }) }
            default:
                break
            }
            if mux.sinceAck >= RelayMuxState.ackEvery {
                sendAck()
            } else if mux.sinceAck > 0 && !ackPending {
                ackPending = true
                q.asyncAfter(deadline: .now() + Self.ackDelay) { [weak self] in
                    guard let self else { return }
                    self.ackPending = false
                    if self.mux.sinceAck > 0 { self.sendAck() }
                }
            }
        }
    }

    private func sendAck() {
        guard mux.resumable, phase == .online, send != nil else { return }
        seal(mux.ackFrame())
    }

    /// Registers a frame in the mux (buffered when v2) and sends it if a link is up.
    private func sendFrame(_ kind: UInt8, _ sid: UInt32, _ body: Data = Data()) {
        let plain = mux.outgoing(kind, sid, body)
        guard phase == .online else { return }
        seal(plain)
    }

    private func seal(_ plain: Data) {
        guard var s = send, let link,
              let c = FondationLog.attempt(.network, "relay.encrypt", { try s.encrypt(plain) }) else { return }
        send = s
        bytesOut += c.count
        let gen = generation
        switch link {
        case .relay(let task):
            task.send(.data(c)) { [weak self] err in
                guard let err, let self else { return }
                self.q.async { self.drop(gen, "Relay send failed: \(err.localizedDescription)") }
            }
        case .direct(let conn):
            conn.send(content: Self.lengthPrefixed(c), completion: .contentProcessed { [weak self] err in
                guard let err, let self else { return }
                self.q.async { self.drop(gen, "Direct send failed: \(err)") }
            })
        }
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: q)
        // With a v2 session, a stream opened during a blip is buffered and sent on resume.
        if phase == .online || (mux.resumable && mux.sessionID != nil) { attach(c) } else { waiting.append(c) }
    }

    private func attach(_ c: NWConnection) {
        let sid = nextStream
        nextStream &+= 2
        streams[sid] = c
        if phase != .online { deferred.insert(sid) }
        sendFrame(RelayMuxState.frameOpen, sid)
        pump(c, sid)
    }

    private func unpark() {
        guard !parked.isEmpty, !mux.overWindow else { return }
        let p = parked
        parked = [:]
        for (sid, c) in p where streams[sid] === c { pump(c, sid) }
    }

    private func pump(_ c: NWConnection, _ sid: UInt32) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            self.q.async {
                guard self.streams[sid] === c else { c.cancel(); return }
                if let data, !data.isEmpty { self.sendFrame(RelayMuxState.frameData, sid, data) }
                if done || err != nil {
                    if self.streams.removeValue(forKey: sid) != nil { self.sendFrame(RelayMuxState.frameClose, sid) }
                    c.cancel()
                } else if self.mux.overWindow {
                    self.parked[sid] = c
                } else {
                    self.pump(c, sid)
                }
            }
        }
    }

    // MARK: Diagnostics

    private static let logger = Logger(subsystem: "com.ultra.fondation", category: "relay")

    /// os_log plus a small rolling file (Caches/relay-tunnel.log) that can be copied off a
    /// device with `devicectl device copy from`. Never logs tokens or payloads.
    private func log(_ msg: String) {
        Self.logger.info("\(msg, privacy: .public)")
        Self.appendDiagnostic("[\(target.hostID.suffix(6))] \(msg)")
    }

    /// Millisecond timestamps: the log measures launch and resume latencies.
    nonisolated(unsafe) private static let stampFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func appendDiagnostic(_ line: String) {
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("relay-tunnel.log")
        let stamp = stampFormatter.string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            if let size = try? h.seekToEnd(), size > 512 * 1024 {
                try? h.truncate(atOffset: 0)
            }
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

public extension Notification.Name {
    /// Posted (any queue) when a Fondation Connect tunnel comes online; `userInfo["port"]` is
    /// its loopback port. The store wakes its event stream at once instead of waiting out a
    /// backoff that started while the link was down.
    static let fondationTransportOnline = Notification.Name("fondation.transport.online")
}
