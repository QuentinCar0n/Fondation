import Foundation
import Testing
@testable import FondationKit

/// Proof helper for the profile image screenshots, against a LOCAL account service only
/// (FILE mail mode). Plays the Mac: signs in a test address as the root device, enrolls a
/// private daemon, writes the Mac app's keys and session to FONDATION_AVATAR_PROOF_DIR (the
/// caller stores them in a dedicated Keychain slot), then approves every iPhone that signs in
/// to the same account for FONDATION_AVATAR_PROOF_SECONDS. Skipped unless
/// FONDATION_AVATAR_PROOF_DIR, FONDATION_AVATAR_PROOF_ACCOUNT_URL, FONDATION_AVATAR_PROOF_MAIL_DIR
/// and FONDATION_AVATAR_PROOF_DAEMON_URL are set; refuses any non-loopback service.
@Suite struct AccountAvatarProofHelper {
    let env = ProcessInfo.processInfo.environment

    func json(_ d: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with: d) as? [String: Any] ?? [:] }

    func lastCode(_ dir: String) throws -> String {
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".eml") }.sorted()
        let raw = try String(contentsOfFile: dir + "/" + (files.last ?? ""), encoding: .utf8)
        let re = try NSRegularExpression(pattern: #"enter this code: (\d{4}) (\d{4})"#)
        guard let m = re.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let a = Range(m.range(at: 1), in: raw), let b = Range(m.range(at: 2), in: raw) else { throw URLError(.cannotParseResponse) }
        return String(raw[a]) + String(raw[b])
    }

    @Test func macRootForAvatarProof() async throws {
        guard let out = env["FONDATION_AVATAR_PROOF_DIR"], let a = env["FONDATION_AVATAR_PROOF_ACCOUNT_URL"],
              let mailDir = env["FONDATION_AVATAR_PROOF_MAIL_DIR"], let d = env["FONDATION_AVATAR_PROOF_DAEMON_URL"],
              let accountURL = URL(string: a), let daemon = URL(string: d) else { return }
        try #require(accountURL.host == "127.0.0.1" || accountURL.host == "localhost", "local service only")
        let api = AccountAPI(base: accountURL)
        let email = env["FONDATION_AVATAR_PROOF_EMAIL"] ?? "avatar-proof@example.test"
        let mac = AccountDeviceKeys(noise: .init(), signing: .init())

        var comps = URLComponents(url: daemon.appendingPathComponent("api/cloud/identity"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "purpose", value: "enroll"), .init(name: "bound", value: mac.deviceID)]
        var ident = try json(try await URLSession.shared.data(from: comps.url!).0)
        let macName = env["FONDATION_AVATAR_PROOF_MAC_NAME"] ?? (ident["name"] as? String ?? "Proof Mac")

        try await api.emailStart(email)
        try await Task.sleep(for: .milliseconds(300))
        let macSession = try await api.emailVerify(email: email, code: try lastCode(mailDir), keys: mac, name: macName, platform: "macos")
        #expect(macSession.deviceStatus == "approved")
        _ = try await api.send("PATCH", "v1/account", body: ["display_name": env["FONDATION_AVATAR_PROOF_NAME"] ?? "Avery Proof"], token: macSession.accessToken)

        let hid = ident["host_id"] as! String
        let hNoise = AccountB64.decode(ident["noise_pub"] as! String)!
        let hSign = AccountB64.decode(ident["sign_pub"] as! String)!
        ident.removeValue(forKey: "host_id"); ident.removeValue(forKey: "code")
        ident["name"] = macName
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

        // Keys (64 bytes: noise then signing) and session, for the Mac app's Keychain slot.
        let keyHex = (mac.noise.rawRepresentation + mac.signing.rawRepresentation).map { String(format: "%02x", $0) }.joined()
        try keyHex.write(toFile: out + "/mac-keys.hex", atomically: true, encoding: .utf8)
        // The app gets its own session of the same device: the helper refreshes the other one.
        try await Task.sleep(for: .milliseconds(1100))
        try await api.emailStart(email)
        try await Task.sleep(for: .milliseconds(300))
        var saved = try await api.emailVerify(email: email, code: try lastCode(mailDir), keys: mac, name: macName, platform: "macos")
        saved.obtainedAt = Date()
        try JSONEncoder().encode(saved).write(to: URL(fileURLWithPath: out + "/mac-session.json"))
        print("AVATAR_PROOF_MAC_READY host=\(hid) device=\(mac.deviceID)")

        let seconds = Int(env["FONDATION_AVATAR_PROOF_SECONDS"] ?? "") ?? 0
        var session = macSession
        var approved = Set<String>()
        for _ in 0..<seconds {
            try await Task.sleep(for: .seconds(1))
            if session.obtainedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? false { session = try await api.refresh(session.refreshToken) }
            let devs = try json(try await api.send("GET", "v1/devices", token: session.accessToken))["devices"] as? [[String: Any]] ?? []
            for phone in devs where phone["status"] as? String == "pending" {
                guard let pid = phone["id"] as? String, !approved.contains(pid),
                      let noise = (phone["noise_pub"] as? String).flatMap(AccountB64.decode),
                      let sign = (phone["sign_pub"] as? String).flatMap(AccountB64.decode) else { continue }
                let cert = mac.sign(AccountCerts.deviceCert(id: pid, noise: noise, sign: sign, issuer: mac.deviceID))
                _ = try await api.send("POST", "v1/devices/\(pid)/approve", body: ["cert_sig": AccountB64.encode(cert)], token: session.accessToken)
                approved.insert(pid)
                print("AVATAR_PROOF_DEVICE_APPROVED device=\(pid)")
            }
        }
    }

    /// Sets the test account's photo the way the apps do: any image (HEIC here) through
    /// AvatarImageIO, centre crop, JPEG upload. Uses a fresh session of the proof Mac keys.
    /// Skipped unless FONDATION_AVATAR_PROOF_UPLOAD names an image file.
    @Test func uploadPhotoForAvatarProof() async throws {
        guard let file = env["FONDATION_AVATAR_PROOF_UPLOAD"], let out = env["FONDATION_AVATAR_PROOF_DIR"],
              let a = env["FONDATION_AVATAR_PROOF_ACCOUNT_URL"], let mailDir = env["FONDATION_AVATAR_PROOF_MAIL_DIR"],
              let accountURL = URL(string: a) else { return }
        try #require(accountURL.host == "127.0.0.1" || accountURL.host == "localhost", "local service only")
        let hex = try String(contentsOfFile: out + "/mac-keys.hex", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var raw = Data()
        var i = hex.startIndex
        while i < hex.endIndex { let j = hex.index(i, offsetBy: 2); raw.append(UInt8(hex[i..<j], radix: 16)!); i = j }
        let keys = AccountDeviceKeys(noise: try .init(rawRepresentation: raw.prefix(32)), signing: try .init(rawRepresentation: raw.suffix(32)))
        let api = AccountAPI(base: accountURL)
        let email = env["FONDATION_AVATAR_PROOF_EMAIL"] ?? "avatar-proof@example.test"
        try await api.emailStart(email)
        try await Task.sleep(for: .milliseconds(300))
        let session = try await api.emailVerify(email: email, code: try lastCode(mailDir), keys: keys, name: env["FONDATION_AVATAR_PROOF_MAC_NAME"] ?? "Proof Mac", platform: "macos")
        let img = try #require(AvatarImageIO.load(try Data(contentsOf: URL(fileURLWithPath: file))))
        let crop = AvatarCrop(imageSize: CGSize(width: img.width, height: img.height), viewport: 300)
        let jpeg = try #require(AvatarImageIO.croppedJPEG(img, rect: crop.cropRect))
        let (body, _) = try await api.sendRaw("PUT", "v1/account/avatar", body: jpeg, contentType: "image/jpeg", token: session.accessToken)
        print("AVATAR_PROOF_UPLOADED \(String(decoding: body, as: UTF8.self))")
        _ = try? await api.send("POST", "v1/auth/logout", body: [String: Any](), token: session.accessToken)
    }
}
