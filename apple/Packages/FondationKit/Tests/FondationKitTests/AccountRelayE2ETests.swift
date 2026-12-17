import CryptoKit
import Foundation
import Testing
@testable import FondationKit

/// End-to-end through an account service and a private daemon. Skipped unless
/// FONDATION_E2E_ACCOUNT_URL and FONDATION_E2E_DAEMON_URL are set, plus one code source:
/// FONDATION_E2E_MAIL_DIR (local service writing .eml files) or FONDATION_E2E_MAIL_TEST_KEY
/// (deployed service in explicit test mode: the code is read from /v1/test/mailbox, nothing is
/// sent; FONDATION_E2E_EMAIL_DOMAIN must be the service's MAIL_TEST_DOMAIN). Optional
/// FONDATION_E2E_PROJECT: a project name the daemon must expose through the relay.
/// Keys are generated in memory (never the Keychain); the address is a test address.
@Suite struct AccountRelayE2ETests {
    let env = ProcessInfo.processInfo.environment

    func latestCode(_ dir: String, after: Date) throws -> String {
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".eml") }.sorted()
        for f in files.reversed() {
            let path = (dir as NSString).appendingPathComponent(f)
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            guard let m = attrs[.modificationDate] as? Date, m >= after.addingTimeInterval(-1) else { continue }
            let text = try String(contentsOfFile: path, encoding: .utf8)
            if let r = text.range(of: #"\b\d{4} ?\d{4}\b"#, options: .regularExpression) {
                return text[r].replacingOccurrences(of: " ", with: "")
            }
        }
        throw AccountAPIError(status: 0, code: "no_mail", message: "no code")
    }

    func mailboxCode(_ base: URL, _ email: String, key: String) async throws -> String {
        var comps = URLComponents(url: base.appendingPathComponent("v1/test/mailbox"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "email", value: email)]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let text = (try json(data))["text"] as? String ?? ""
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let r = text.range(of: #"\b\d{4} ?\d{4}\b"#, options: .regularExpression) else {
            throw AccountAPIError(status: 0, code: "no_mail", message: "no code in test mailbox")
        }
        return text[r].replacingOccurrences(of: " ", with: "")
    }

    func signIn(_ api: AccountAPI, _ email: String, _ keys: AccountDeviceKeys, _ name: String, _ platform: String, mailDir: String?) async throws -> AccountSession {
        let t = Date()
        try await api.emailStart(email)
        try await Task.sleep(for: .milliseconds(300))
        let code: String
        if let key = env["FONDATION_E2E_MAIL_TEST_KEY"] {
            code = try await mailboxCode(api.base, email, key: key)
        } else {
            code = try latestCode(mailDir ?? "", after: t)
        }
        return try await api.emailVerify(email: email, code: code, keys: keys, name: name, platform: platform)
    }

    func json(_ d: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with: d) as? [String: Any] ?? [:] }

    @Test func phoneReachesPrivateDaemonOnlyThroughRelay() async throws {
        let mail = env["FONDATION_E2E_MAIL_DIR"]
        guard let a = env["FONDATION_E2E_ACCOUNT_URL"], let d = env["FONDATION_E2E_DAEMON_URL"],
              mail != nil || env["FONDATION_E2E_MAIL_TEST_KEY"] != nil,
              let accountURL = URL(string: a), let daemon = URL(string: d) else { return }
        let api = AccountAPI(base: accountURL)
        let domain = env["FONDATION_E2E_EMAIL_DOMAIN"] ?? "example.com"
        let email = "relay-e2e-\(Int(Date().timeIntervalSince1970))@\(domain)"
        let mac = AccountDeviceKeys(noise: .init(), signing: .init())
        let phone = AccountDeviceKeys(noise: .init(), signing: .init())

        // 1. The Mac signs in first and becomes the account root.
        let macSession = try await signIn(api, email, mac, "E2E Mac", "macos", mailDir: mail)
        #expect(macSession.deviceStatus == "approved")

        // 2. The Mac enrolls the private daemon and hands it the root locally.
        var comps = URLComponents(url: daemon.appendingPathComponent("api/cloud/identity"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "purpose", value: "enroll"), .init(name: "bound", value: mac.deviceID)]
        var ident = try json(try await URLSession.shared.data(from: comps.url!).0)
        let hid = ident["host_id"] as! String
        let hNoise = AccountB64.decode(ident["noise_pub"] as! String)!
        let hSign = AccountB64.decode(ident["sign_pub"] as! String)!
        ident.removeValue(forKey: "host_id"); ident.removeValue(forKey: "code")
        ident["cert_sig"] = AccountB64.encode(mac.sign(AccountCerts.hostCert(id: hid, noise: hNoise, sign: hSign, issuer: mac.deviceID)))
        let enrolled = try json(try await api.send("POST", "v1/hosts/enroll", body: ident, token: macSession.accessToken))
        var link = URLRequest(url: daemon.appendingPathComponent("api/cloud/link"))
        link.httpMethod = "POST"
        link.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The daemon links only with its API token (`<data dir>/api-token`).
        if let t = ProcessInfo.processInfo.environment["FONDATION_E2E_DAEMON_TOKEN"] { link.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        link.httpBody = try JSONSerialization.data(withJSONObject: [
            "account_url": a, "host_token": enrolled["host_token"] as! String,
            "root_device_id": mac.deviceID, "root_sign_pub": AccountB64.encode(mac.signPub),
        ])
        let (_, linkResp) = try await URLSession.shared.data(for: link)
        #expect((linkResp as? HTTPURLResponse)?.statusCode == 200)

        var online = false
        for _ in 0..<40 where !online {
            try await Task.sleep(for: .milliseconds(250))
            let st = try json(try await URLSession.shared.data(from: daemon.appendingPathComponent("api/cloud/status")).0)
            online = st["relay"] as? String == "online"
        }
        #expect(online)

        // 3. The phone signs in: pending until the Mac approves it.
        var phoneSession = try await signIn(api, email, phone, "E2E iPhone", "ios", mailDir: mail)
        #expect(phoneSession.deviceStatus == "pending")
        #expect(phoneSession.approvalCode == phone.approvalCode)
        let devs = try json(try await api.send("GET", "v1/devices", token: macSession.accessToken))["devices"] as! [[String: Any]]
        let pending = try #require(devs.first { $0["id"] as? String == phone.deviceID })
        #expect(pending["approval_code"] as? String == phone.approvalCode)
        let cert = mac.sign(AccountCerts.deviceCert(id: phone.deviceID, noise: phone.noisePub, sign: phone.signPub, issuer: mac.deviceID))
        _ = try await api.send("POST", "v1/devices/\(phone.deviceID)/approve", body: ["cert_sig": AccountB64.encode(cert)], token: macSession.accessToken)
        phoneSession = try await api.refresh(phoneSession.refreshToken)

        // 4. The phone lists machines and opens the sealed tunnel.
        let hosts = try json(try await api.send("GET", "v1/hosts", token: phoneSession.accessToken))["hosts"] as! [[String: Any]]
        let host = try #require(hosts.first { $0["id"] as? String == hid })
        #expect(host["online"] as? Bool == true)
        let token = phoneSession.accessToken
        let tunnel = AccountRelayTunnel(target: .init(relayBase: accountURL, hostID: hid, hostNoisePub: hNoise, hostName: "e2e"), keys: phone, accessToken: { token })
        try tunnel.start()
        defer { tunnel.stop() }
        #expect(tunnel.port != UInt16(daemon.port ?? 0))

        let (provData, provResp) = try await URLSession.shared.data(from: tunnel.localBaseURL.appendingPathComponent("api/providers"))
        #expect((provResp as? HTTPURLResponse)?.statusCode == 200)
        let ids = (try JSONSerialization.jsonObject(with: provData) as? [[String: Any]] ?? []).compactMap { $0["instance_id"] as? String }
        #expect(ids.contains("replay"))

        // The account routes of the daemon are not reachable through the relay.
        let (_, cloudResp) = try await URLSession.shared.data(from: tunnel.localBaseURL.appendingPathComponent("api/cloud/status"))
        #expect((cloudResp as? HTTPURLResponse)?.statusCode == 403)

        // A large response streams through the 16 KiB mux chunks intact.
        let (shell, shellResp) = try await URLSession.shared.data(from: tunnel.localBaseURL.appendingPathComponent("api/shell"))
        #expect((shellResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(shell.count > 0)
        if let project = env["FONDATION_E2E_PROJECT"] {
            #expect(String(decoding: shell, as: UTF8.self).contains(project))
        }
        #expect(tunnel.bytesIn > 0 && tunnel.bytesOut > 0)
        print("E2E_PROOF host=\(hid) tunnel_port=\(tunnel.port) providers=\(ids) shell_bytes=\(shell.count) sealed_in=\(tunnel.bytesIn) sealed_out=\(tunnel.bytesOut)")

        // 5. Revocation cuts the phone off.
        let at = Int64(Date().timeIntervalSince1970)
        let rev = mac.sign(AccountCerts.revocation(target: phone.deviceID, issuer: mac.deviceID, at: at))
        _ = try await api.send("POST", "v1/devices/\(phone.deviceID)/revoke", body: ["revocation_sig": AccountB64.encode(rev), "at": at], token: macSession.accessToken)
        await #expect(throws: AccountAPIError.self) { _ = try await api.send("GET", "v1/hosts", token: token) }
    }
}
