import Foundation
import Testing
@testable import FondationKit

/// Fondation Connect under a hostile network, end to end: the real tunnel, the real relay, a
/// private daemon, and fault-injecting proxies in front of the relay (latency, stalls, every
/// connection killed every few seconds). Skipped unless these are set:
/// FONDATION_CHAOS_ACCOUNT_URL (account service, used for sign-in),
/// FONDATION_CHAOS_DEVICE_RELAY_URL (proxy the phone uses), FONDATION_CHAOS_HOST_RELAY_URL
/// (proxy the daemon uses), FONDATION_CHAOS_DAEMON_URL, FONDATION_E2E_MAIL_DIR.
/// Optional FONDATION_CHAOS_SECONDS (default 40). Never sends a prompt to any provider.
@Suite struct AccountRelayChaosTests {
    let env = ProcessInfo.processInfo.environment

    final class Counters: @unchecked Sendable {
        let lock = NSLock()
        var ok = 0, failed = 0, latencies: [Double] = [], errors: [String] = []
        var wsPings = 0, wsPingFailures = 0
        func add(_ f: (Counters) -> Void) { lock.lock(); f(self); lock.unlock() }
    }

    final class PingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var v = 0
        func set(_ x: Int) { lock.lock(); v = x; lock.unlock() }
        func get() -> Int { lock.lock(); defer { lock.unlock() }; return v }
    }

    @Test func tunnelSurvivesAHostileNetwork() async throws {
        guard let a = env["FONDATION_CHAOS_ACCOUNT_URL"], let dr = env["FONDATION_CHAOS_DEVICE_RELAY_URL"],
              let hr = env["FONDATION_CHAOS_HOST_RELAY_URL"], let d = env["FONDATION_CHAOS_DAEMON_URL"],
              let mail = env["FONDATION_E2E_MAIL_DIR"],
              let accountURL = URL(string: a), let deviceRelay = URL(string: dr), let daemon = URL(string: d) else { return }
        let seconds = Double(env["FONDATION_CHAOS_SECONDS"] ?? "40") ?? 40
        let e2e = AccountRelayE2ETests()
        let api = AccountAPI(base: accountURL)
        let email = "chaos-\(Int(Date().timeIntervalSince1970))@example.com"
        let mac = AccountDeviceKeys(noise: .init(), signing: .init())
        let phone = AccountDeviceKeys(noise: .init(), signing: .init())
        let macSession = try await e2e.signIn(api, email, mac, "Chaos Mac", "macos", mailDir: mail)

        // Enroll the daemon; it reaches the relay through its own faulty proxy.
        var comps = URLComponents(url: daemon.appendingPathComponent("api/cloud/identity"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "purpose", value: "enroll"), .init(name: "bound", value: mac.deviceID)]
        var ident = try e2e.json(try await URLSession.shared.data(from: comps.url!).0)
        let hid = ident["host_id"] as! String
        let hNoise = AccountB64.decode(ident["noise_pub"] as! String)!
        let hSign = AccountB64.decode(ident["sign_pub"] as! String)!
        ident.removeValue(forKey: "host_id"); ident.removeValue(forKey: "code")
        ident["cert_sig"] = AccountB64.encode(mac.sign(AccountCerts.hostCert(id: hid, noise: hNoise, sign: hSign, issuer: mac.deviceID)))
        let enrolled = try e2e.json(try await api.send("POST", "v1/hosts/enroll", body: ident, token: macSession.accessToken))
        var link = URLRequest(url: daemon.appendingPathComponent("api/cloud/link"))
        link.httpMethod = "POST"
        link.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The daemon links only with its API token (`<data dir>/api-token`).
        if let t = ProcessInfo.processInfo.environment["FONDATION_E2E_DAEMON_TOKEN"] { link.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        link.httpBody = try JSONSerialization.data(withJSONObject: [
            "account_url": hr, "host_token": enrolled["host_token"] as! String,
            "root_device_id": mac.deviceID, "root_sign_pub": AccountB64.encode(mac.signPub),
        ])
        _ = try await URLSession.shared.data(for: link)

        var phoneSession = try await e2e.signIn(api, email, phone, "Chaos iPhone", "ios", mailDir: mail)
        let cert = mac.sign(AccountCerts.deviceCert(id: phone.deviceID, noise: phone.noisePub, sign: phone.signPub, issuer: mac.deviceID))
        _ = try await api.send("POST", "v1/devices/\(phone.deviceID)/approve", body: ["cert_sig": AccountB64.encode(cert)], token: macSession.accessToken)
        phoneSession = try await api.refresh(phoneSession.refreshToken)
        let token = phoneSession.accessToken
        // The daemon must see the approved phone before the first handshake.
        try await Task.sleep(for: .seconds(1))
        var dev = URLRequest(url: daemon.appendingPathComponent("api/cloud/enabled"))
        dev.httpMethod = "POST"
        dev.setValue("application/json", forHTTPHeaderField: "Content-Type")
        dev.httpBody = try JSONSerialization.data(withJSONObject: ["enabled": true])
        _ = try await URLSession.shared.data(for: dev)

        let tunnel = AccountRelayTunnel(target: .init(relayBase: deviceRelay, hostID: hid, hostNoisePub: hNoise, hostName: "chaos"), keys: phone, accessToken: { token })
        try tunnel.start()
        defer { tunnel.stop() }
        var waited = 0
        while tunnel.phase != .online && waited < 120 { try await Task.sleep(for: .milliseconds(250)); waited += 1 }
        #expect(tunnel.phase == .online)
        let base = tunnel.localBaseURL

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.httpMaximumConnectionsPerHost = 6
        let http = URLSession(configuration: cfg)
        let c = Counters()

        // A long-lived WebSocket (the app's event stream) must stay open through every kill.
        var wsComps = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        wsComps.scheme = "ws"; wsComps.path = "/ws-json"
        let ws = http.webSocketTask(with: wsComps.url!)
        ws.resume()
        let end = Date().addingTimeInterval(seconds)
        // URLSession only processes pongs while a receive is pending: keep one outstanding, and
        // count the frames the daemon pushes (the shell snapshot first).
        let wsFrames = PingBox()
        @Sendable func receive() {
            ws.receive { r in
                if case .success = r { wsFrames.set(wsFrames.get() + 1); receive() }
            }
        }
        receive()
        let wsTask = Task {
            while Date() < end {
                // A pong must come back within 10 s (sendPing never calls back on a stuck socket).
                let box = PingBox()
                ws.sendPing { err in box.set(err == nil ? 1 : 2) }
                var waitedMs = 0
                while box.get() == 0 && waitedMs < 10000 { try? await Task.sleep(for: .milliseconds(50)); waitedMs += 50 }
                let ok = box.get() == 1
                c.add { $0.wsPings += 1; if !ok { $0.wsPingFailures += 1; $0.errors.append("ws ping \(box.get() == 0 ? "timeout" : "error")") } }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // Steady request traffic: three parallel loops of GET /api/shell.
        await withTaskGroup(of: Void.self) { g in
            for _ in 0..<3 {
                g.addTask {
                    while Date() < end {
                        let t0 = Date()
                        do {
                            let (data, resp) = try await http.data(from: base.appendingPathComponent("api/shell"))
                            let good = (resp as? HTTPURLResponse)?.statusCode == 200 && !data.isEmpty
                            c.add { if good { $0.ok += 1; $0.latencies.append(Date().timeIntervalSince(t0)) } else { $0.failed += 1 } }
                        } catch {
                            c.add { $0.failed += 1; $0.errors.append(error.localizedDescription) }
                        }
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                }
            }
        }
        _ = await wsTask.value
        let wsAlive = ws.closeCode == .invalid
        ws.cancel(with: .normalClosure, reason: nil)
        let sorted = c.latencies.sorted()
        func pct(_ p: Double) -> Int { sorted.isEmpty ? 0 : Int(sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] * 1000) }
        print("CHAOS_RESULT seconds=\(Int(seconds)) requests_ok=\(c.ok) requests_failed=\(c.failed) p50_ms=\(pct(0.5)) p95_ms=\(pct(0.95)) max_ms=\(pct(1)) ws_alive=\(wsAlive) ws_frames=\(wsFrames.get()) ws_pings=\(c.wsPings) ws_ping_failures=\(c.wsPingFailures) link_attempts=\(tunnel.sessionsOpened) resumes=\(tunnel.resumes) last_connect_ms=\(tunnel.lastConnectMs) link=\(tunnel.linkKind.rawValue) errors=\(Set(c.errors).sorted().prefix(3))")
        #expect(c.failed == 0)
        #expect(wsAlive)
        #expect(c.wsPingFailures == 0)
    }
}
