import AppKit
import CommonCrypto
import Foundation
import Security
import SQLite3

// Wave 4A, import de cookies d'un navigateur installé (T3 IntegrationsSettings, « Import from »).
// Lecture seule des fichiers du navigateur : Safari (Cookies.binarycookies, Full Disk Access),
// Firefox (cookies.sqlite), Chromium (Cookies, valeurs déchiffrées avec la clé « Safe Storage » du trousseau).

struct ImportedCookie: Codable, Hashable {
    var domain: String
    var name: String
    var value: String
    var path: String
    /// Secondes Unix, nil pour un cookie de session.
    var expires: Double?
    var secure: Bool
    var httpOnly: Bool
}

enum CookieReadError: Error {
    /// macOS refuse la lecture : Full Disk Access manquant (Safari).
    case permission
    case notFound
    case failed(String)
}

enum BrowserCookieReader {
    struct Source: Identifiable, Hashable {
        let id: String
        let name: String
        let app: String
        enum Engine: Hashable { case safari, firefox, chromium(profile: String, keychain: String) }
        let engine: Engine
    }

    static let sources: [Source] = {
        let support = home("Library/Application Support")
        return [
            Source(id: "com.apple.Safari", name: "Safari", app: "/Applications/Safari.app", engine: .safari),
            Source(id: "com.google.Chrome", name: "Google Chrome", app: "/Applications/Google Chrome.app",
                   engine: .chromium(profile: support + "/Google/Chrome/Default", keychain: "Chrome Safe Storage")),
            Source(id: "company.thebrowser.Browser", name: "Arc", app: "/Applications/Arc.app",
                   engine: .chromium(profile: support + "/Arc/User Data/Default", keychain: "Arc Safe Storage")),
            Source(id: "com.brave.Browser", name: "Brave Browser", app: "/Applications/Brave Browser.app",
                   engine: .chromium(profile: support + "/BraveSoftware/Brave-Browser/Default", keychain: "Brave Safe Storage")),
            Source(id: "com.microsoft.edgemac", name: "Microsoft Edge", app: "/Applications/Microsoft Edge.app",
                   engine: .chromium(profile: support + "/Microsoft Edge/Default", keychain: "Microsoft Edge Safe Storage")),
            Source(id: "org.mozilla.firefox", name: "Firefox", app: "/Applications/Firefox.app", engine: .firefox),
        ]
    }()

    static func installed() -> [Source] {
        sources.filter { $0.id == "com.apple.Safari" || FileManager.default.fileExists(atPath: $0.app) }
    }

    static func isRunning(_ s: Source) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: s.id).isEmpty
    }

    static func read(_ s: Source) throws -> [ImportedCookie] {
        switch s.engine {
        case .safari: return try readSafari()
        case .firefox: return try readFirefox()
        case .chromium(let profile, let keychain): return try readChromium(profile: profile, keychain: keychain)
        }
    }

    private static func home(_ rel: String) -> String {
        (NSHomeDirectory() as NSString).appendingPathComponent(rel)
    }

    /// Lit un fichier ; EPERM/EACCES (protection TCC) devient `.permission`.
    private static func contents(_ path: String) throws -> Data {
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch let e as NSError {
            let posix = (e.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            if e.code == NSFileReadNoPermissionError || posix == Int(EPERM) || posix == Int(EACCES) { throw CookieReadError.permission }
            if e.code == NSFileReadNoSuchFileError { throw CookieReadError.notFound }
            throw CookieReadError.failed(e.localizedDescription)
        }
    }

    // ── Safari : Cookies.binarycookies ──

    static func readSafari() throws -> [ImportedCookie] {
        let paths = [home("Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"),
                     home("Library/Cookies/Cookies.binarycookies")]
        var lastError: Error = CookieReadError.notFound
        for p in paths {
            do { return try parseBinaryCookies(try contents(p)) } catch CookieReadError.notFound { continue } catch { lastError = error }
        }
        throw lastError
    }

    static func parseBinaryCookies(_ d: Data) throws -> [ImportedCookie] {
        let b = [UInt8](d)
        func be32(_ o: Int) -> Int { o + 4 <= b.count ? Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3]) : 0 }
        func le32(_ o: Int) -> Int { o + 4 <= b.count ? Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 : 0 }
        func le64d(_ o: Int) -> Double {
            guard o + 8 <= b.count else { return 0 }
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(b[o + i]) << (8 * UInt64(i)) }
            return Double(bitPattern: v)
        }
        func cstr(_ o: Int) -> String {
            guard o < b.count else { return "" }
            var e = o
            while e < b.count, b[e] != 0 { e += 1 }
            return String(decoding: b[o..<e], as: UTF8.self)
        }
        guard b.count > 8, String(decoding: b[0..<4], as: UTF8.self) == "cook" else { throw CookieReadError.failed("Unknown cookie file format.") }
        let pages = be32(4)
        var sizes: [Int] = []
        for i in 0..<pages { sizes.append(be32(8 + 4 * i)) }
        var pageStart = 8 + 4 * pages
        var out: [ImportedCookie] = []
        for size in sizes {
            let count = le32(pageStart + 4)
            for i in 0..<count {
                let c = pageStart + le32(pageStart + 8 + 4 * i)
                let flags = le32(c + 8)
                let url = cstr(c + le32(c + 16))
                let name = cstr(c + le32(c + 20))
                let path = cstr(c + le32(c + 24))
                let value = cstr(c + le32(c + 28))
                let expiry = le64d(c + 40)
                guard !name.isEmpty, !url.isEmpty else { continue }
                out.append(ImportedCookie(domain: url, name: name, value: value, path: path.isEmpty ? "/" : path,
                                          expires: expiry > 0 ? expiry + 978_307_200 : nil,
                                          secure: flags & 1 != 0, httpOnly: flags & 4 != 0))
            }
            pageStart += size
        }
        return out
    }

    // ── SQLite (copie d'abord : la base du navigateur peut être verrouillée) ──

    private static func copyDatabase(_ path: String) throws -> URL {
        _ = try contents(path)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-cookies-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("db.sqlite")
        try FileManager.default.copyItem(atPath: path, toPath: dst.path)
        for ext in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: path + ext) {
            try? FileManager.default.copyItem(atPath: path + ext, toPath: dst.path + ext)
        }
        return dst
    }

    private static func query(_ db: URL, _ sql: String, _ row: (OpaquePointer) -> Void) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let h = handle else {
            throw CookieReadError.failed("Could not open the cookie database.")
        }
        defer { sqlite3_close(h) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &stmt, nil) == SQLITE_OK, let st = stmt else {
            throw CookieReadError.failed(String(cString: sqlite3_errmsg(h)))
        }
        defer { sqlite3_finalize(st) }
        while sqlite3_step(st) == SQLITE_ROW { row(st) }
    }

    private static func text(_ st: OpaquePointer, _ i: Int32) -> String {
        sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
    }

    private static func blob(_ st: OpaquePointer, _ i: Int32) -> Data {
        guard let p = sqlite3_column_blob(st, i) else { return Data() }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(st, i)))
    }

    // ── Firefox : cookies.sqlite du profil le plus récent ──

    static func readFirefox() throws -> [ImportedCookie] {
        let root = home("Library/Application Support/Firefox/Profiles")
        let fm = FileManager.default
        let candidates = ((try? fm.contentsOfDirectory(atPath: root)) ?? [])
            .map { (root as NSString).appendingPathComponent($0) + "/cookies.sqlite" }
            .filter { fm.fileExists(atPath: $0) }
            .sorted {
                let a = (try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date) ?? .distantPast
                let b = (try? fm.attributesOfItem(atPath: $1)[.modificationDate] as? Date) ?? .distantPast
                return a > b
            }
        guard let db = candidates.first else { throw CookieReadError.notFound }
        let copy = try copyDatabase(db)
        defer { try? fm.removeItem(at: copy.deletingLastPathComponent()) }
        var out: [ImportedCookie] = []
        try query(copy, "SELECT host, name, value, path, expiry, isSecure, isHttpOnly FROM moz_cookies") { st in
            let raw = Double(sqlite3_column_int64(st, 4))
            out.append(ImportedCookie(domain: text(st, 0), name: text(st, 1), value: text(st, 2), path: text(st, 3),
                                      expires: raw <= 0 ? nil : (raw > 100_000_000_000 ? raw / 1000 : raw),
                                      secure: sqlite3_column_int(st, 5) != 0, httpOnly: sqlite3_column_int(st, 6) != 0))
        }
        return out
    }

    // ── Chromium : Cookies, valeurs « v10 » en AES-128-CBC ──

    static func readChromium(profile: String, keychain: String) throws -> [ImportedCookie] {
        let fm = FileManager.default
        guard let db = [profile + "/Network/Cookies", profile + "/Cookies"].first(where: { fm.fileExists(atPath: $0) }) else {
            throw CookieReadError.notFound
        }
        let copy = try copyDatabase(db)
        defer { try? fm.removeItem(at: copy.deletingLastPathComponent()) }
        var version = 0
        try? query(copy, "SELECT value FROM meta WHERE key = 'version'") { st in version = Int(text(st, 0)) ?? 0 }
        let key = try chromiumKey(service: keychain)
        var out: [ImportedCookie] = []
        try query(copy, "SELECT host_key, name, value, encrypted_value, path, expires_utc, is_secure, is_httponly FROM cookies") { st in
            var value = text(st, 2)
            let enc = blob(st, 3)
            if value.isEmpty, enc.count > 3, enc.prefix(3) == Data("v10".utf8),
               var plain = decrypt(enc.dropFirst(3), key: key) {
                if version >= 24, plain.count >= 32 { plain = plain.dropFirst(32) }
                value = String(decoding: plain, as: UTF8.self)
            }
            let micros = Double(sqlite3_column_int64(st, 5))
            out.append(ImportedCookie(domain: text(st, 0), name: text(st, 1), value: value, path: text(st, 4),
                                      expires: micros <= 0 ? nil : micros / 1_000_000 - 11_644_473_600,
                                      secure: sqlite3_column_int(st, 6) != 0, httpOnly: sqlite3_column_int(st, 7) != 0))
        }
        return out.filter { !$0.value.isEmpty }
    }

    /// Mot de passe « <Navigateur> Safe Storage » du trousseau (macOS demande l'accord), dérivé en clé AES.
    private static func chromiumKey(service: String) throws -> Data {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess, let pw = item as? Data else {
            throw CookieReadError.failed("The keychain did not return \(service).")
        }
        var key = Data(count: kCCKeySizeAES128)
        let salt = Data("saltysalt".utf8)
        let rc = key.withUnsafeMutableBytes { k in
            pw.withUnsafeBytes { p in
                salt.withUnsafeBytes { s in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.baseAddress?.assumingMemoryBound(to: Int8.self), pw.count,
                                         s.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                         k.baseAddress?.assumingMemoryBound(to: UInt8.self), kCCKeySizeAES128)
                }
            }
        }
        guard rc == kCCSuccess else { throw CookieReadError.failed("Could not derive the cookie key.") }
        return key
    }

    private static func decrypt(_ data: Data, key: Data) -> Data? {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let outCount = out.count
        let rc = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, v.baseAddress, d.baseAddress, data.count,
                                o.baseAddress, outCount, &moved)
                    }
                }
            }
        }
        guard rc == kCCSuccess else { return nil }
        return out.prefix(moved)
    }

    // ── Écriture dans le profil Fondation ──

    static func profileDirectory(_ profile: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("FondationUltra/BrowserProfiles/\(profile)")
    }

    /// Fusionne avec les cookies déjà importés (même domaine, nom et chemin : le nouveau gagne).
    /// Fichier en 0600 : il contient des valeurs de session.
    static func store(_ cookies: [ImportedCookie], profile: String) throws -> Int {
        let dir = profileDirectory(profile)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("imported-cookies.json")
        var merged: [String: ImportedCookie] = [:]
        if let d = try? Data(contentsOf: file), let old = try? JSONDecoder().decode([ImportedCookie].self, from: d) {
            for c in old { merged["\(c.domain)\t\(c.name)\t\(c.path)"] = c }
        }
        let now = Date().timeIntervalSince1970
        let fresh = cookies.filter { $0.expires.map { $0 > now } ?? true }
        for c in fresh { merged["\(c.domain)\t\(c.name)\t\(c.path)"] = c }
        let data = try JSONEncoder().encode(Array(merged.values))
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return fresh.count
    }
}
