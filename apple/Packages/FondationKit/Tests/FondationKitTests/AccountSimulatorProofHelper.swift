import Foundation
import Testing
@testable import FondationKit

/// Proof helper for the iPhone simulator walkthrough against a deployed service in explicit
/// test mode. Plays the Mac: signs in with a test address, enrolls a private daemon, writes the
/// address to FONDATION_PROOF_EMAIL_FILE, then approves the first iPhone that signs in to the
/// same account within four minutes. Skipped unless FONDATION_PROOF_EMAIL_FILE,
/// FONDATION_E2E_ACCOUNT_URL, FONDATION_E2E_DAEMON_URL and FONDATION_E2E_MAIL_TEST_KEY are set.
@Suite struct AccountSimulatorProofHelper {
    let env = ProcessInfo.processInfo.environment

    func json(_ d: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with: d) as? [String: Any] ?? [:] }

    @Test func macEnrollsDaemonThenApprovesSimulatorPhone() async throws {
        guard let out = env["FONDATION_PROOF_EMAIL_FILE"], let a = env["FONDATION_E2E_ACCOUNT_URL"], let d = env["FONDATION_E2E_DAEMON_URL"],
              let key = env["FONDATION_E2E_MAIL_TEST_KEY"], let accountURL = URL(string: a), let daemon = URL(string: d) else { return }
        let e2e = AccountRelayE2ETests()
        let api = AccountAPI(base: accountURL)
        let domain = env["FONDATION_E2E_EMAIL_DOMAIN"] ?? "fondation-test.invalid"
        let email = "sim-proof-\(Int(Date().timeIntervalSince1970))@\(domain)"
        let mac = AccountDeviceKeys(noise: .init(), signing: .init())

        try await api.emailStart(email)
        try await Task.sleep(for: .milliseconds(300))
        let macSession = try await api.emailVerify(email: email, code: e2e.mailboxCode(accountURL, email, key: key), keys: mac, name: "Proof Mac", platform: "macos")
        #expect(macSession.deviceStatus == "approved")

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
        _ = try await URLSession.shared.data(for: link)
        try email.write(toFile: out, atomically: true, encoding: .utf8)
        print("PROOF_MAC_READY host=\(hid)")

        var session = macSession
        for _ in 0..<240 {
            try await Task.sleep(for: .seconds(1))
            if session.obtainedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? false { session = try await api.refresh(session.refreshToken) }
            let devs = try json(try await api.send("GET", "v1/devices", token: session.accessToken))["devices"] as? [[String: Any]] ?? []
            guard let phone = devs.first(where: { $0["status"] as? String == "pending" && $0["platform"] as? String == "ios" }),
                  let pid = phone["id"] as? String,
                  let noise = (phone["noise_pub"] as? String).flatMap(AccountB64.decode),
                  let sign = (phone["sign_pub"] as? String).flatMap(AccountB64.decode) else { continue }
            let cert = mac.sign(AccountCerts.deviceCert(id: pid, noise: noise, sign: sign, issuer: mac.deviceID))
            _ = try await api.send("POST", "v1/devices/\(pid)/approve", body: ["cert_sig": AccountB64.encode(cert)], token: session.accessToken)
            print("PROOF_PHONE_APPROVED device=\(pid) code=\(AccountCerts.approvalCode(signPub: sign, noisePub: noise))")
            return
        }
        Issue.record("no pending iPhone within four minutes")
    }
}
