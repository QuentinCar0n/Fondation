import CryptoKit
import Foundation
import Network

/// A device's end of Fondation Connect: one WebSocket to the relay, one Noise_IK channel to
/// the daemon, and a loopback listener whose TCP streams are multiplexed into that channel.
/// The rest of the app talks to `http://127.0.0.1:<port>` as if the daemon were local.
public final class AccountRelayTunnel: @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, connecting, online
        case approvalRequired(code: String, host: String)
        case failed(String)
    }

    public struct Target: Sendable {
        public var relayBase: URL   // https://account... (ws(s) is derived)
        public var hostID: String
        public var hostNoisePub: Data
        public var hostName: String
        public init(relayBase: URL, hostID: String, hostNoisePub: Data, hostName: String) {
            self.relayBase = relayBase; self.hostID = hostID; self.hostNoisePub = hostNoisePub; self.hostName = hostName
        }
    }

    private static let frameOpen: UInt8 = 1, frameData: UInt8 = 2, frameClose: UInt8 = 3, frameControl: UInt8 = 4
    private let q = DispatchQueue(label: "fondation.relay.tunnel")
    private let target: Target
    private let keys: AccountDeviceKeys
    private let accessToken: @Sendable () async -> String?
    private var listener: NWListener?
    private var ws: URLSessionWebSocketTask?
    private var send: NoiseCipher?
    private var receive: NoiseCipher?
    private var streams: [UInt32: NWConnection] = [:]
    private var waiting: [NWConnection] = []
    private var nextStream: UInt32 = 1
    private var phaseHandler: (@Sendable (Phase) -> Void)?
    public private(set) var port: UInt16 = 0
    public private(set) var phase: Phase = .idle {
        didSet { let p = phase; let h = phaseHandler; DispatchQueue.main.async { h?(p) } }
    }
    public private(set) var bytesIn = 0
    public private(set) var bytesOut = 0

    public init(target: Target, keys: AccountDeviceKeys, accessToken: @escaping @Sendable () async -> String?) {
        self.target = target
        self.keys = keys
        self.accessToken = accessToken
    }

    public var localBaseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    public func onPhase(_ h: @escaping @Sendable (Phase) -> Void) { q.async { self.phaseHandler = h } }

    /// A stable port per host so the app's per-URL cache survives relaunches.
    public static func preferredPort(for hostID: String) -> UInt16 {
        let h = Array(SHA256.hash(data: Data(hostID.utf8)))
        let v = (UInt16(h[0]) << 8) | UInt16(h[1])
        return 47000 + v % 8000
    }

    /// Binds the loopback listener (fallback: any free port) and starts the relay session.
    public func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.preferredPort(for: target.hostID))!)
        params.allowLocalEndpointReuse = true
        let l: NWListener
        if let bound = try? NWListener(using: params) {
            l = bound
        } else {
            let any = NWParameters.tcp
            any.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            l = try NWListener(using: any)
        }
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { [unowned self] st in
            if case .ready = st { self.port = l.port?.rawValue ?? 0; ready.signal() }
            if case .failed = st { ready.signal() }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) } // already on q
        l.start(queue: q)
        _ = ready.wait(timeout: .now() + 3)
        listener = l
        connect()
    }

    public func stop() {
        q.async {
            self.ws?.cancel(with: .goingAway, reason: nil)
            self.ws = nil
            self.listener?.cancel()
            self.listener = nil
            for c in self.streams.values { c.cancel() }
            for c in self.waiting { c.cancel() }
            self.streams = [:]
            self.waiting = []
            self.phase = .idle
        }
    }

    /// Reconnects the relay session (after approval, or after a drop).
    public func reconnect() { q.async { self.connect() } }

    private func connect() {
        ws?.cancel(with: .goingAway, reason: nil)
        send = nil
        receive = nil
        phase = .connecting
        var comps = URLComponents(url: target.relayBase.appendingPathComponent("v1/relay/connect"), resolvingAgainstBaseURL: false)!
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.queryItems = [URLQueryItem(name: "host", value: target.hostID)]
        let task = URLSession.shared.webSocketTask(with: comps.url!)
        task.maximumMessageSize = 1 << 20
        ws = task
        task.resume()
        Task { await self.login(task) }
    }

    private func fail(_ msg: String) {
        q.async {
            self.phase = .failed(msg)
            for c in self.streams.values { c.cancel() }
            self.streams = [:]
        }
    }

    private func login(_ task: URLSessionWebSocketTask) async {
        do {
            guard case .string(let s) = try await task.receive(),
                  let ch = try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                  let nonceS = ch["nonce"] as? String, let nonce = AccountB64.decode(nonceS) else { return fail("Relay login failed.") }
            guard let token = await accessToken() else { return fail("Sign in again.") }
            let sig = keys.sign(AccountCerts.proofOfPossession(purpose: "relay-device", id: keys.deviceID, nonce: nonce))
            let auth = try JSONSerialization.data(withJSONObject: ["type": "auth", "token": token, "sig": AccountB64.encode(sig)])
            try await task.send(.string(String(decoding: auth, as: UTF8.self)))
            guard case .string(let r) = try await task.receive() else { return fail("Relay login failed.") }
            if !r.contains("\"ready\"") {
                return fail(r.contains("host_offline") ? "Relay is offline." : "The relay refused this device.")
            }
            // Noise_IK handshake with the daemon's certified static key.
            let prologue = Data("fondation-relay/1\n\(target.hostID)\n\(keys.deviceID)".utf8)
            var hs = try NoiseIKInitiator(staticKey: keys.noise, remoteStatic: target.hostNoisePub, prologue: prologue)
            let m1 = try hs.writeMessage1(payload: Data(#"{"client":"fondation-apple"}"#.utf8))
            try await task.send(.data(m1))
            guard case .data(let m2) = try await task.receive() else { return fail("The machine did not answer.") }
            let (payload, sendCipher, r2) = try hs.readMessage2(m2)
            let info = (try? JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
            if info["status"] as? String == "approval_required" {
                let code = info["code"] as? String ?? ""
                let host = info["host"] as? String ?? target.hostName
                q.async { self.phase = .approvalRequired(code: code, host: host) }
                task.cancel(with: .normalClosure, reason: nil)
                return
            }
            q.async {
                self.send = sendCipher
                self.receive = r2
                self.phase = .online
                let pending = self.waiting
                self.waiting = []
                for c in pending { self.attach(c) }
                self.readLoop(task)
            }
        } catch {
            fail("Relay is offline.")
        }
    }

    private func readLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.q.async {
                guard self.ws === task else { return }
                switch result {
                case .failure:
                    self.phase = .failed("Relay is offline.")
                    for c in self.streams.values { c.cancel() }
                    self.streams = [:]
                case .success(.data(let d)):
                    self.onCipher(d)
                    self.readLoop(task)
                case .success:
                    self.readLoop(task)
                }
            }
        }
    }

    private func onCipher(_ d: Data) {
        guard var r = receive, let plain = try? r.decrypt(d), plain.count >= 5 else {
            phase = .failed("The secure channel closed.")
            ws?.cancel(with: .protocolError, reason: nil)
            return
        }
        receive = r
        bytesIn += d.count
        let kind = plain[plain.startIndex]
        let sid = plain.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let body = plain.dropFirst(5)
        switch kind {
        case Self.frameData:
            streams[sid]?.send(content: Data(body), completion: .contentProcessed { _ in })
        case Self.frameClose:
            if let c = streams.removeValue(forKey: sid) { c.send(content: nil, isComplete: true, completion: .contentProcessed { _ in c.cancel() }) }
        default:
            break
        }
    }

    private func sendFrame(_ kind: UInt8, _ sid: UInt32, _ body: Data = Data()) {
        guard var s = send, let task = ws else { return }
        var plain = Data([kind])
        withUnsafeBytes(of: sid.bigEndian) { plain.append(contentsOf: $0) }
        plain.append(body)
        guard let c = try? s.encrypt(plain) else { return }
        send = s
        bytesOut += c.count
        task.send(.data(c)) { _ in }
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: q)
        if phase == .online { attach(c) } else { waiting.append(c) }
    }

    private func attach(_ c: NWConnection) {
        let sid = nextStream
        nextStream &+= 2
        streams[sid] = c
        sendFrame(Self.frameOpen, sid)
        pump(c, sid)
    }

    private func pump(_ c: NWConnection, _ sid: UInt32) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            self.q.async {
                if let data, !data.isEmpty { self.sendFrame(Self.frameData, sid, data) }
                if done || err != nil {
                    if self.streams.removeValue(forKey: sid) != nil { self.sendFrame(Self.frameClose, sid) }
                    c.cancel()
                } else {
                    self.pump(c, sid)
                }
            }
        }
    }
}
