#if os(macOS)
import CryptoKit
import Foundation
import Observation
import WebKit

/// A browser profile of the Mac: its own cookies, sign-ins and cache, under an id that never changes.
public struct BrowserProfile: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    /// The profile that keeps the store the browser tab used before each profile had its own.
    var usesFirstStore = false
    /// The name in an earlier version, to find the data that version kept.
    var earlierName: String?
    /// Some sign-ins of the earlier version could not be kept. Shown in Settings > Browser until closed.
    public internal(set) var lostSignIns = false

    init(id: UUID = UUID(), name: String, usesFirstStore: Bool = false, earlierName: String? = nil) {
        self.id = id
        self.name = name
        self.usesFirstStore = usesFirstStore
        self.earlierName = earlierName
    }
}

/// The rule for the name of a profile, the same when it is typed and when it is imported.
public enum BrowserProfileName {
    public enum Refusal: Error, Equatable { case empty, characters, tooLong, taken }

    public static let maxLength = 64

    /// The name to save. Names that differ only by case are the same name.
    public static func check(_ raw: String, others: [String]) throws(Refusal) -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw .empty }
        if name == "." || name == ".." || name.unicodeScalars.contains(where: isRefused) { throw .characters }
        if name.count > maxLength { throw .tooLong }
        if others.contains(where: { same($0, name) }) { throw .taken }
        return name
    }

    static func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }

    /// A name that passes `check`, as close as possible to `raw`.
    static func repaired(_ raw: String, others: [String]) -> String {
        let kept = String(String.UnicodeScalarView(raw.unicodeScalars.map { isRefused($0) ? "-" : $0 }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = kept.isEmpty || kept == "." || kept == ".." ? "Profile" : String(kept.prefix(maxLength - 4))
        return free(base, others: others)
    }

    /// `base`, else `base 2`, `base 3`...
    public static func free(_ base: String, others: [String]) -> String {
        var name = base
        var n = 2
        while others.contains(where: { same($0, name) }) { name = "\(base) \(n)"; n += 1 }
        return name
    }

    private static func isRefused(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: c == "/" || c == ":"
        }
    }
}

/// Where the profiles keep their data: WebKit in the app, memory in tests.
@MainActor
public protocol BrowserProfileStores {
    func jar(_ profile: BrowserProfile) -> any BrowserCookieJar
    /// Erases the cookies, the cache and the site data of a profile.
    func clear(_ profile: BrowserProfile) async
    /// Removes the store of a removed profile. Throws while a tab still uses it.
    func remove(_ id: UUID) async throws
}

/// The browser profiles of this Mac.
///
/// The list is saved under `savedKey`. The two keys of an earlier version hold names only; they are
/// read as requests to add profiles (that version's list, or a settings import), then removed.
@MainActor
@Observable
public final class BrowserProfiles {
    public static let maxProfiles = 10
    nonisolated static let savedKey = "fondation.browser.profiles"
    nonisolated static let namesKey = "pref.browser.profiles"
    nonisolated static let defaultNameKey = "pref.browser.defaultProfile"

    /// Launches that try to move the data of an earlier version.
    nonisolated static let maxTries = 3

    private struct Saved: Codable {
        var profiles: [BrowserProfile]
        var defaultId: UUID
        /// Removed profiles whose store WebKit still holds.
        var removals: [UUID]
        /// Launches that could not move the data of a folder, by its path.
        var tries: [String: Int]
    }

    public private(set) var profiles: [BrowserProfile] = []
    public private(set) var defaultId = UUID()
    @ObservationIgnored private(set) var removals: [UUID] = []
    @ObservationIgnored private var tries: [String: Int] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let files: EarlierProfileData?
    @ObservationIgnored private let stores: any BrowserProfileStores
    @ObservationIgnored private var starting: Task<Void, Never>?

    /// `earlierFiles`: the profiles folder of an earlier version, nil when this app has none.
    public init(defaults: UserDefaults, earlierFiles: URL?, stores: any BrowserProfileStores) {
        self.defaults = defaults
        files = earlierFiles.map(EarlierProfileData.init(root:))
        self.stores = stores
        if !load() {
            // Kept aside: the ids in it name stores that still hold data.
            if let data = defaults.data(forKey: Self.savedKey) { defaults.set(data, forKey: Self.savedKey + ".unreadable") }
            addFirstProfiles()
        }
        addRequestedProfiles()
    }

    private func load() -> Bool {
        guard let data = defaults.data(forKey: Self.savedKey),
              let saved = try? JSONDecoder().decode(Saved.self, from: data), !saved.profiles.isEmpty else { return false }
        profiles = saved.profiles
        defaultId = saved.defaultId
        removals = saved.removals
        tries = saved.tries
        return true
    }

    public var defaultProfile: BrowserProfile { profiles.first { $0.id == defaultId } ?? profiles[0] }

    private var names: [String] { profiles.map(\.name) }

    // MARK: List

    @discardableResult
    public func add(_ raw: String) throws(BrowserProfileName.Refusal) -> BrowserProfile {
        let profile = BrowserProfile(name: try BrowserProfileName.check(raw, others: names))
        profiles.append(profile)
        save()
        return profile
    }

    public func rename(_ id: UUID, to raw: String) throws(BrowserProfileName.Refusal) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].name = try BrowserProfileName.check(raw, others: profiles.filter { $0.id != id }.map(\.name))
        save()
    }

    /// Closes the line of Settings > Browser about sign-ins that could not be kept.
    public func acknowledgeLostSignIns() {
        for i in profiles.indices { profiles[i].lostSignIns = false }
        save()
    }

    public func setDefault(_ id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        defaultId = id
        save()
    }

    // MARK: Data

    /// Puts cookies read from another browser in a profile. Returns how many the profile now holds.
    public func importCookies(_ cookies: [ImportedCookie], into id: UUID) async -> Int {
        await start()
        guard let profile = profiles.first(where: { $0.id == id }) else { return 0 }
        return await CookieTransfer.put(cookies, in: stores.jar(profile), keepExisting: false).stored
    }

    /// Erases the cookies and the cache of a profile. The profile stays.
    public func clear(_ id: UUID) async throws {
        await start()
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        try eraseEarlierData(of: profile)
        await stores.clear(profile)
    }

    /// Removes a profile and its data. The last profile stays.
    public func remove(_ id: UUID) async throws {
        await start()
        guard profiles.count > 1, let profile = profiles.first(where: { $0.id == id }) else { return }
        try eraseEarlierData(of: profile)
        profiles.removeAll { $0.id == id }
        if defaultId == id { defaultId = profiles[0].id }
        if !profile.usesFirstStore { removals.append(id) }
        save()
        await stores.clear(profile)
        await finishRemovals()
    }

    /// Erases only a folder directly inside the profiles folder that belongs to `profile`.
    private func eraseEarlierData(of profile: BrowserProfile) throws {
        guard let files else { return }
        for place in earlierPlaces() where place.owner == profile.id {
            guard files.isDirectChild(place.folder) else { throw EarlierProfileData.Failure.outside }
            try files.erase(place.folder)
        }
    }

    private func finishRemovals() async {
        for id in removals {
            do {
                try await stores.remove(id)
                removals.removeAll { $0 == id }
                save()
            } catch {
                // A tab still uses the store: asked again at the next launch.
                FondationLog.problem(.persistence, "browser_profile.remove", "later")
            }
        }
    }

    // MARK: Launch

    /// Finishes removals and moves the data of an earlier version, once per launch.
    /// Every call returns when that work is done.
    public func start() async {
        if starting == nil {
            starting = Task {
                guard let files else { return await finishRemovals() }
                await files.alone(waiting: { self.reload() }) {
                    self.reload()
                    await self.finishRemovals()
                    await self.moveEarlierData()
                }
            }
        }
        await starting?.value
    }

    /// `start`, for a tab that waits to load its page: at most `limit`.
    func ready(within limit: Duration = .seconds(5)) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Once(done)
            Task { await start(); once.finish() }
            Task { try? await Task.sleep(for: limit); once.finish() }
        }
    }

    @MainActor
    private final class Once {
        private var done: CheckedContinuation<Void, Never>?
        init(_ done: CheckedContinuation<Void, Never>) { self.done = done }
        func finish() { done?.resume(); done = nil }
    }

    /// Another copy of the app may have changed the list since this one read it.
    private func reload() {
        defaults.synchronize()
        _ = load()
    }

    /// Moves the data of an earlier version into the stores of the profiles. It is erased from its
    /// old place once the store gives all of it back; else it stays whole, for `maxTries` launches.
    /// The last one keeps what the store took, and marks the profile.
    private func moveEarlierData() async {
        guard let files else { return }
        for place in earlierPlaces() {
            var owner = profiles.first { $0.id == place.owner }
            if owner == nil {
                // A folder that no profile claims: it gets a profile of its own name.
                let name = place.folder.lastPathComponent
                let profile = BrowserProfile(name: BrowserProfileName.repaired(name, others: names), earlierName: name)
                profiles.append(profile)
                save()
                owner = profile
            }
            guard let owner else { continue }
            var whole = false
            if let data = try? files.read(place.folder) {
                whole = await CookieTransfer.put(data, in: stores.jar(owner), keepExisting: true).missing == 0
            }
            let key = place.folder.path
            if !whole {
                tries[key, default: 0] += 1
                FondationLog.problem(.persistence, "browser_profile.move", "try \(tries[key] ?? 0)")
                save()
                guard tries[key, default: 0] >= Self.maxTries else { continue }
            }
            do { try files.erase(place.folder) } catch {
                FondationLog.problem(.persistence, "browser_profile.move", "\(type(of: error))")
                continue
            }
            tries[key] = nil
            if !whole, let i = profiles.firstIndex(where: { $0.id == owner.id }) { profiles[i].lostSignIns = true }
            save()
        }
    }

    /// The data found, each folder with the one profile it belongs to.
    private func earlierPlaces() -> [(folder: URL, owner: UUID?)] {
        guard let files else { return [] }
        let claimed = profiles.compactMap { p in p.earlierName.flatMap(files.folder).map { (id: p.id, folder: $0) } }
        var places: [(folder: URL, owner: UUID?)] = files.children().map { folder in
            let name = folder.lastPathComponent
            let owner = claimed.first { $0.folder.path == folder.path }?.id
                ?? profiles.first { $0.earlierName.map { BrowserProfileName.same($0, name) } ?? false }?.id
                ?? profiles.first { $0.earlierName == nil && BrowserProfileName.same($0.name, name) }?.id
            return (folder, owner)
        }
        // Names such as "a/b": their data is elsewhere in the app's data folder.
        for claim in claimed where !files.isDirectChild(claim.folder) && files.holdsData(claim.folder)
            && !places.contains(where: { BrowserProfileName.same($0.folder.path, claim.folder.path) }) {
            places.append((claim.folder, claim.id))
        }
        return places
    }

    // MARK: Names of an earlier version, or of a settings import

    private func requested() -> (names: [String], defaultName: String?) {
        let raw = defaults.object(forKey: Self.namesKey)
        let names = raw as? [String]
            ?? (raw as? String).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
        return (names, defaults.string(forKey: Self.defaultNameKey))
    }

    /// The first launch with stable ids: every name of the earlier list gets a profile. The default
    /// one keeps the store the browser tab used until now, so its sign-ins stay.
    private func addFirstProfiles() {
        let earlier = requested()
        let list = earlier.names.isEmpty ? ["Default"] : earlier.names
        let first = earlier.defaultName.flatMap(list.firstIndex(of:)) ?? 0
        for (i, name) in list.enumerated() {
            // The id comes from the name here: two copies of the app that start at once agree on it.
            let id = Self.firstId(name, copy: list[..<i].count { $0 == name })
            profiles.append(BrowserProfile(id: id, name: BrowserProfileName.repaired(name, others: names),
                                           usesFirstStore: i == first, earlierName: name))
        }
        defaultId = profiles[first].id
        save()
        forgetRequest()
    }

    private static func firstId(_ name: String, copy: Int) -> UUID {
        var b = Array(SHA256.hash(data: Data("fondation.browser.profile/\(copy)/\(name)".utf8)).prefix(16))
        b[6] = b[6] & 0x0F | 0x80
        b[8] = b[8] & 0x3F | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// Adds the profiles a settings import asked for. A name already there is that profile; a name
    /// the rule refuses is left out.
    public func addRequestedProfiles() {
        guard defaults.object(forKey: Self.namesKey) != nil || defaults.object(forKey: Self.defaultNameKey) != nil else { return }
        let request = requested()
        for raw in request.names {
            if let name = try? BrowserProfileName.check(raw, others: names) { profiles.append(BrowserProfile(name: name)) }
        }
        if let name = request.defaultName, let match = profiles.first(where: { BrowserProfileName.same($0.name, name) }) {
            defaultId = match.id
        }
        save()
        forgetRequest()
    }

    private func forgetRequest() {
        defaults.removeObject(forKey: Self.namesKey)
        defaults.removeObject(forKey: Self.defaultNameKey)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(Saved(profiles: profiles, defaultId: defaultId, removals: removals, tries: tries)) else { return }
        defaults.set(data, forKey: Self.savedKey)
    }
}
#endif
