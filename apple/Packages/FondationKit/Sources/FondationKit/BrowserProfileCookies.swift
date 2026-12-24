#if os(macOS)
import Foundation
import WebKit

// Cookies of the Mac's browser profiles: how they enter the store of a profile. And the place where
// an earlier version kept the data of the profiles.

/// A cookie read from an installed browser.
public struct ImportedCookie: Codable, Hashable, Sendable {
    public var domain: String
    public var name: String
    public var value: String
    public var path: String
    /// Unix seconds, nil for a session cookie.
    public var expires: Double?
    public var secure: Bool
    public var httpOnly: Bool

    public init(domain: String, name: String, value: String, path: String, expires: Double?, secure: Bool, httpOnly: Bool) {
        self.domain = domain
        self.name = name
        self.value = value
        self.path = path
        self.expires = expires
        self.secure = secure
        self.httpOnly = httpOnly
    }

    func isLive(at now: Date) -> Bool { expires.map { $0 > now.timeIntervalSince1970 } ?? true }

    /// Nil when these fields do not make a cookie (an empty name, for example).
    public var httpCookie: HTTPCookie? {
        var fields: [HTTPCookiePropertyKey: Any] = [
            .domain: domain, .path: path.isEmpty ? "/" : path, .name: name, .value: value,
        ]
        if secure { fields[.secure] = "TRUE" }
        if httpOnly { fields[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let expires { fields[.expires] = Date(timeIntervalSince1970: expires) } else { fields[.discard] = "TRUE" }
        return HTTPCookie(properties: fields)
    }
}

/// The cookies of one profile.
@MainActor
public protocol BrowserCookieJar {
    func cookies() async -> [HTTPCookie]
    func set(_ cookie: HTTPCookie) async
    func delete(_ cookie: HTTPCookie) async
}

extension WKHTTPCookieStore: BrowserCookieJar {
    public func cookies() async -> [HTTPCookie] { await allCookies() }
    public func set(_ cookie: HTTPCookie) async { await setCookie(cookie) }
    public func delete(_ cookie: HTTPCookie) async { await deleteCookie(cookie) }
}

/// Puts cookies in a jar, then reads the jar back.
@MainActor
enum CookieTransfer {
    /// The three fields that name a cookie.
    struct Key: Hashable {
        let domain, name, path: String
        init(_ c: HTTPCookie) {
            domain = c.domain.lowercased()
            name = c.name
            path = c.path
        }
    }

    struct Result: Equatable {
        /// Cookies the jar holds after the transfer.
        var stored = 0
        /// Cookies the jar does not give back as they were sent.
        var missing = 0
    }

    /// `keepExisting`: a cookie the jar already holds is newer, and stays as it is.
    static func put(_ cookies: [ImportedCookie], in jar: any BrowserCookieJar, keepExisting: Bool, now: Date = Date()) async -> Result {
        var sent: [Key: HTTPCookie] = [:]
        var result = Result()
        for cookie in cookies where cookie.isLive(at: now) {
            guard let c = cookie.httpCookie else { result.missing += 1; continue }
            sent[Key(c)] = c
        }
        let before = keepExisting ? Set(await jar.cookies().map(Key.init)) : []
        for (key, cookie) in sent where !before.contains(key) { await jar.set(cookie) }
        let after = Dictionary(await jar.cookies().map { (Key($0), $0) }, uniquingKeysWith: { _, last in last })
        for (key, cookie) in sent {
            guard let held = after[key] else { result.missing += 1; continue }
            if before.contains(key) || same(held, cookie) { result.stored += 1; continue }
            // Not the cookie that was sent: taken out, so the next try does not find it there.
            await jar.delete(held)
            result.missing += 1
        }
        return result
    }

    private static func same(_ a: HTTPCookie, _ b: HTTPCookie) -> Bool {
        a.value == b.value && a.isSecure == b.isSecure && a.isHTTPOnly == b.isHTTPOnly
    }
}

/// The profile data of an earlier version, one folder per profile name. Reads and erases one file by
/// its name, and an empty folder it leaves. Never follows a symbolic link inside the app's data
/// folder and never erases a folder with something in it.
struct EarlierProfileData {
    enum Failure: LocalizedError {
        case outside
        var errorDescription: String? { "Quit and reopen Fondation, then try again." }
    }

    static let fileName = "imported-cookies.json"

    /// The app's data folder, without symbolic links.
    let base: URL
    let root: URL

    init(root: URL) {
        base = root.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        self.root = base.appendingPathComponent(root.lastPathComponent, isDirectory: true).standardizedFileURL
    }

    /// The folder an earlier version used for `name`, nil when it is not inside the app's data folder.
    func folder(_ name: String) -> URL? {
        guard !name.contains("\0") else { return nil }
        let folder = URL(fileURLWithPath: root.path + "/" + name, isDirectory: true).standardizedFileURL
        return isInside(folder) ? folder : nil
    }

    /// In the app's data folder, with no symbolic link on the way.
    private func isInside(_ folder: URL) -> Bool {
        (folder.path == base.path || folder.path.hasPrefix(base.path + "/"))
            && folder.resolvingSymlinksInPath().standardizedFileURL.path == folder.path
    }

    func isDirectChild(_ folder: URL) -> Bool {
        folder.path != root.path && folder.deletingLastPathComponent().standardizedFileURL.path == root.path
    }

    /// Whether `folder` holds data, as a plain file.
    func holdsData(_ folder: URL) -> Bool { Self.kind(folder.appendingPathComponent(Self.fileName)) == .typeRegular }

    /// The folders directly inside the profiles folder that hold data.
    func children() -> [URL] {
        guard Self.kind(root) == .typeDirectory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.sorted().compactMap(folder).filter { isDirectChild($0) && Self.kind($0) == .typeDirectory && holdsData($0) }
    }

    func read(_ folder: URL) throws -> [ImportedCookie] {
        try JSONDecoder().decode([ImportedCookie].self, from: Data(contentsOf: folder.appendingPathComponent(Self.fileName)))
    }

    /// Erases the data of `folder`, then `folder` when it is a direct child and is empty.
    func erase(_ folder: URL) throws {
        guard isInside(folder) else { throw Failure.outside }
        let file = folder.appendingPathComponent(Self.fileName)
        if Self.kind(file) == .typeRegular, unlink(file.path) != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        if isDirectChild(folder) { rmdir(folder.path) }
    }

    /// Runs `work` for one app at a time. An app that finds another one at work waits for it to end,
    /// then leaves `work` out. The lock is on the data folder: no file is made for it.
    @MainActor
    func alone(waiting: @MainActor () async -> Void, _ work: @MainActor () async -> Void) async {
        let lock = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard lock >= 0 else { return await work() } // no data folder yet
        defer { close(lock) }
        if flock(lock, LOCK_EX | LOCK_NB) == 0 { return await work() }
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        await waiting()
    }

    /// The type of the item itself, a symbolic link included.
    private static func kind(_ url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }
}
#endif
