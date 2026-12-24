#if os(macOS)
@testable import FondationKit
import Foundation
import Testing
import WebKit

/// Browser profiles of the Mac: one id and one store each, whatever their name, and the data of an
/// earlier version moved to its new place. Everything here is in a temporary folder.
@MainActor
struct BrowserProfilesTests {
    @MainActor final class Jar: BrowserCookieJar {
        var held: [HTTPCookie] = []
        weak var stores: Stores?
        /// Names the jar does not keep.
        var refused: Set<String> = []
        /// Names the jar keeps with another value.
        var altered: Set<String> = []
        func cookies() async -> [HTTPCookie] { held }
        func set(_ cookie: HTTPCookie) async {
            stores?.sets.append(cookie.name)
            if stores?.slow == true { try? await Task.sleep(for: .milliseconds(250)) }
            guard !refused.contains(cookie.name) else { return }
            held.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            var c = cookie
            if altered.contains(cookie.name), var p = cookie.properties { p[.value] = "other"; c = HTTPCookie(properties: p)! }
            held.append(c)
        }
        func delete(_ cookie: HTTPCookie) async {
            held.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
        }
        var values: [String: String] { Dictionary(held.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a }) }
    }

    @MainActor final class Stores: BrowserProfileStores {
        struct InUse: Error {}
        let first = Jar()
        var jars: [UUID: Jar] = [:]
        var inUse: Set<UUID> = []
        var removed: [UUID] = []
        /// Names of every cookie that was sent, in order.
        var sets: [String] = []
        var slow = false
        init() { first.stores = self }
        func own(_ p: BrowserProfile) -> Jar {
            if p.usesFirstStore { return first }
            if let j = jars[p.id] { return j }
            let j = Jar()
            j.stores = self
            jars[p.id] = j
            return j
        }
        func jar(_ profile: BrowserProfile) -> any BrowserCookieJar { own(profile) }
        func clear(_ profile: BrowserProfile) async { own(profile).held = [] }
        func remove(_ id: UUID) async throws {
            if inUse.contains(id) { throw InUse() }
            jars[id] = nil
            removed.append(id)
        }
    }

    /// `<temp>/<id>/App`, the data folder of the app in a test.
    let app = FileManager.default.temporaryDirectory.appendingPathComponent("profiles-\(UUID().uuidString)/App", isDirectory: true)
    let defaults = UserDefaults(suiteName: "profiles-\(UUID().uuidString)")!
    let stores = Stores()
    var root: URL { app.appendingPathComponent("BrowserProfiles", isDirectory: true) }

    /// A launch of the app.
    func launch() -> BrowserProfiles { BrowserProfiles(defaults: defaults, earlierFiles: root, stores: stores) }

    /// What an earlier version left: its list of names and its default one.
    func earlier(_ names: [String], default name: String = "Default") throws {
        defaults.set(String(decoding: try JSONEncoder().encode(names), as: UTF8.self), forKey: "pref.browser.profiles")
        defaults.set(name, forKey: "pref.browser.defaultProfile")
    }

    func cookie(_ name: String, _ value: String = "v", expires: Double? = Date().timeIntervalSince1970 + 86_400) -> ImportedCookie {
        ImportedCookie(domain: ".example.com", name: name, value: value, path: "/", expires: expires, secure: true, httpOnly: true)
    }

    /// Writes the data of an earlier version, at the place that version used for `profile`.
    @discardableResult
    func file(_ profile: String, _ cookies: [ImportedCookie]) throws -> URL {
        let folder = URL(fileURLWithPath: root.path + "/" + profile).standardizedFileURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(EarlierProfileData.fileName)
        try JSONEncoder().encode(cookies).write(to: file)
        return file
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: Ids

    @Test func aNewInstallHasOneProfileThatKeepsItsId() {
        let one = launch()
        #expect(one.profiles.map(\.name) == ["Default"])
        #expect(launch().profiles == one.profiles)
        #expect(launch().defaultId == one.defaultId)
    }

    @Test func aRenameKeepsTheIdAndTheCookies() async throws {
        let p = launch()
        let work = try p.add("Work")
        #expect(await p.importCookies([cookie("a")], into: work.id) == 1)
        try p.rename(work.id, to: "Job")
        let again = launch()
        #expect(again.profiles.last?.name == "Job")
        #expect(again.profiles.last?.id == work.id)
        #expect(stores.jars[work.id]?.values == ["a": "v"])
    }

    @Test func eachProfileHasItsOwnCookies() async throws {
        let p = launch()
        let a = try p.add("A"), b = try p.add("B")
        _ = await p.importCookies([cookie("x", "1")], into: a.id)
        _ = await p.importCookies([cookie("x", "2")], into: b.id)
        #expect(stores.jars[a.id]?.values == ["x": "1"])
        #expect(stores.jars[b.id]?.values == ["x": "2"])
        #expect(stores.first.held.isEmpty)
    }

    @Test func anImportGoesToTheStore() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let p = launch()
        _ = await p.importCookies([cookie("a")], into: p.defaultId)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: app.path) == ["BrowserProfiles"])
    }

    @Test func anImportCountsWhatTheProfileHolds() async {
        let p = launch()
        stores.first.refused = ["no"]
        let n = await p.importCookies([cookie("yes"), cookie("no"), cookie("old", expires: 1)], into: p.defaultId)
        #expect(n == 1)
        #expect(await p.importCookies([cookie("yes", "new")], into: p.defaultId) == 1)
        #expect(stores.first.values == ["yes": "new"])
    }

    // MARK: Names

    @Test func namesFollowOneRule() throws {
        let p = launch()
        for (raw, refusal) in [("", BrowserProfileName.Refusal.empty), ("  ", .empty), (".", .characters), ("..", .characters),
                               ("a/b", .characters), ("../x", .characters), ("a:b", .characters), ("a\u{0}b", .characters),
                               ("a\nb", .characters), (String(repeating: "a", count: 65), .tooLong), ("DEFAULT", .taken)] {
            #expect(throws: refusal, "\(raw.debugDescription)") { try p.add(raw) }
        }
        let work = try p.add("  Work ")
        #expect(work.name == "Work")
        #expect(throws: BrowserProfileName.Refusal.taken) { try p.rename(work.id, to: "default") }
        #expect(throws: BrowserProfileName.Refusal.characters) { try p.rename(work.id, to: "..") }
        try p.rename(work.id, to: "work") // its own name in another case
        #expect(p.profiles.map(\.name) == ["Default", "work"])
        #expect(try p.add("👩‍💻 …été").name == "👩‍💻 …été")
    }

    @Test func aSettingsImportFollowsTheSameRule() throws {
        let p = launch()
        let id = p.defaultId
        try earlier(["default", "Work", "work", "..", "a/b"], default: "Work")
        p.addRequestedProfiles()
        #expect(p.profiles.map(\.name) == ["Default", "Work"])
        #expect(p.profiles[0].id == id)
        #expect(p.defaultProfile.name == "Work")
        // Read once: the next launch keeps a later choice.
        p.setDefault(id)
        #expect(launch().defaultId == id)
        #expect(defaults.object(forKey: "pref.browser.profiles") == nil)
    }

    // MARK: Data of an earlier version

    @Test func earlierDataMovesToItsProfile() async throws {
        try earlier(["Default", "Work"])
        let one = try file("Default", [cookie("d", "1")])
        let two = try file("Work", [cookie("w", "2"), cookie("session", "3", expires: nil), cookie("old", expires: 1)])
        let p = launch()
        await p.start()
        #expect(p.profiles.map(\.name) == ["Default", "Work"])
        #expect(stores.first.values == ["d": "1"]) // the tab's store until now is the default profile's
        #expect(stores.jars[p.profiles[1].id]?.values == ["w": "2", "session": "3"])
        #expect(!exists(one.deletingLastPathComponent()) && !exists(two.deletingLastPathComponent()))
        #expect(exists(root))
    }

    @Test func earlierDataStaysWholeUntilAllOfItMoved() async throws {
        try earlier(["Default"])
        let url = try file("Default", [cookie("a", "1"), cookie("b", "2")])
        let whole = try Data(contentsOf: url)
        stores.first.refused = ["b"]
        await launch().start()
        #expect(try Data(contentsOf: url) == whole)
        stores.first.refused = []
        stores.first.altered = ["b"]
        await launch().start()
        #expect(try Data(contentsOf: url) == whole)
        stores.first.altered = []
        let p = launch()
        await p.start()
        #expect(!exists(url))
        #expect(stores.first.values == ["a": "1", "b": "2"])
        #expect(!p.defaultProfile.lostSignIns)
    }

    @Test func theThirdLaunchKeepsWhatMovedAndSaysSo() async throws {
        try earlier(["Default", "Work"])
        let url = try file("Default", [cookie("a", "1"), cookie("b", "2")])
        let cut = try file("Work", [])
        try Data("{ cut".utf8).write(to: cut)
        stores.first.refused = ["b"]
        for _ in 0..<2 {
            let p = launch()
            await p.start()
            await p.start() // the same launch
            #expect(exists(url) && exists(cut))
            #expect(!p.profiles.contains { $0.lostSignIns })
        }
        let third = launch()
        await third.start()
        #expect(!exists(url) && !exists(cut))
        #expect(stores.first.values == ["a": "1"])
        #expect(third.profiles.filter(\.lostSignIns).map(\.name) == ["Default", "Work"])
        // The line stays until it is closed.
        let next = launch()
        await next.start()
        #expect(next.profiles.contains { $0.lostSignIns })
        next.acknowledgeLostSignIns()
        #expect(!launch().profiles.contains { $0.lostSignIns })
    }

    @Test func twoStartsAtOnceMoveTheDataOnce() async throws {
        try earlier(["Default", "Work"])
        let list = defaults.string(forKey: "pref.browser.profiles")
        let url = try file("Work", [cookie("w")])
        try file("Alone", [cookie("x")]) // no profile claims it
        let one = launch()
        // The second copy of the app read the settings before the first one saved its list.
        defaults.removeObject(forKey: "fondation.browser.profiles")
        defaults.set(list, forKey: "pref.browser.profiles")
        let two = launch()
        #expect(one.profiles == two.profiles)
        stores.slow = true
        async let a: Void = one.start()
        async let b: Void = two.start()
        _ = await (a, b)
        #expect(!exists(url))
        #expect(stores.sets == ["x", "w"])
        #expect(one.profiles.map(\.name) == ["Default", "Work", "Alone"])
        #expect(one.profiles == two.profiles && launch().profiles == one.profiles)
    }

    @Test func twoStartsAtOnceCountAsOneTry() async throws {
        try earlier(["Default"])
        let url = try file("Default", [cookie("a")])
        stores.first.refused = ["a"]
        stores.slow = true
        for _ in 0..<2 {
            let one = launch(), two = launch()
            async let a: Void = one.start()
            async let b: Void = two.start()
            _ = await (a, b)
            #expect(exists(url))
        }
    }

    @Test func aDataFolderThatIsALinkIsTheDataFolder() async throws {
        let disk = app.deletingLastPathComponent().appendingPathComponent("Disk", isDirectory: true)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: app, withDestinationURL: disk)
        try earlier(["Default", ".."])
        let url = try file("Default", [cookie("a")])
        let kept = disk.appendingPathComponent("kept.txt")
        try Data("kept".utf8).write(to: kept)
        let p = launch()
        await p.start()
        try await p.remove(p.profiles[1].id)
        #expect(stores.first.values == ["a": "v"])
        #expect(!exists(url))
        #expect(exists(kept) && exists(disk.appendingPathComponent("BrowserProfiles")))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: app.path) == disk.path)
    }

    @Test func aProfilesFolderThatIsALinkIsLeftAlone() async throws {
        let other = app.deletingLastPathComponent().appendingPathComponent("Other", isDirectory: true)
        let data = other.appendingPathComponent("Work/" + EarlierProfileData.fileName)
        try FileManager.default.createDirectory(at: data.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([cookie("w")]).write(to: data)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: other)
        try earlier(["Default", "Work"])
        for _ in 0..<4 { await launch().start() }
        let p = launch()
        try await p.clear(p.profiles[1].id)
        try await p.remove(p.profiles[1].id)
        #expect(exists(data))
        #expect(stores.jars.values.allSatisfy { $0.held.isEmpty })
    }

    /// What the browser tab got since then is newer.
    @Test func whatTheStoreAlreadyHoldsStays() async throws {
        try earlier(["Default"])
        let url = try file("Default", [cookie("a", "old"), cookie("b")])
        await stores.first.set(try #require(cookie("a", "new").httpCookie))
        await launch().start()
        #expect(stores.first.values == ["a": "new", "b": "v"])
        #expect(!exists(url))
    }

    @Test func aFolderThatNoProfileClaimsGetsItsOwnProfile() async throws {
        try earlier(["Default", "Job"])
        try file("Work", [cookie("w")]) // "Work" was renamed "Job" by the earlier version
        let p = launch()
        await p.start()
        #expect(p.profiles.map(\.name) == ["Default", "Job", "Work"])
        #expect(stores.jars[p.profiles[2].id]?.values == ["w": "v"])
        #expect(launch().profiles == p.profiles)
    }

    @Test func namesThatDifferByCaseDoNotShareData() async throws {
        try earlier(["Default", "Work", "work"])
        try file("work", [cookie("w")]) // the one folder of both on a disk that ignores case
        let p = launch()
        await p.start()
        #expect(p.profiles.map(\.name) == ["Default", "Work", "work 2"])
        #expect(p.profiles.filter { stores.jars[$0.id]?.held.isEmpty == false }.count == 1)
    }

    @Test func anEarlierNameThatIsAPathMovesItsDataOnly() async throws {
        try earlier(["Default", "..", "a/b"])
        let above = try file("..", [cookie("u", "1")])
        let below = try file("a/b", [cookie("n", "2")])
        let other = app.appendingPathComponent("kept.txt")
        try Data("kept".utf8).write(to: other)
        let p = launch()
        await p.start()
        #expect(p.profiles.map(\.name) == ["Default", "Profile", "a-b"])
        #expect(stores.jars[p.profiles[1].id]?.values == ["u": "1"])
        #expect(stores.jars[p.profiles[2].id]?.values == ["n": "2"])
        #expect(!exists(above) && !exists(below))
        #expect(exists(other) && exists(root))
    }

    @Test func aPlaceOutsideTheDataFolderIsLeftAlone() async throws {
        try earlier(["Default", "../../out"])
        let out = try file("../../out", [cookie("o")])
        // A folder of the profiles folder that is a link to another place.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Default"), withDestinationURL: out.deletingLastPathComponent())
        let p = launch()
        await p.start()
        for profile in p.profiles.reversed() { try await p.clear(profile.id) }
        #expect(exists(out))
        #expect(stores.first.held.isEmpty && stores.jars.values.allSatisfy { $0.held.isEmpty })
    }

    // MARK: Remove and clear

    @Test func removeErasesOnlyTheFolderOfItsProfile() async throws {
        try earlier(["Default", "Work", "Home"])
        let work = try file("Work", [cookie("w")]), home = try file("Home", [cookie("h")])
        let p = launch()
        // Both stay after the launch: the stores do not take them.
        for profile in p.profiles { stores.own(profile).refused = ["w", "h"] }
        await p.start()
        let id = p.profiles[1].id
        try await p.remove(id)
        #expect(p.profiles.map(\.name) == ["Default", "Home"])
        #expect(!exists(work) && exists(home))
        #expect(stores.removed == [id])
    }

    @Test func removeStaysInTheProfilesFolder() async throws {
        try earlier(["Default", "..", "."])
        let above = try file("..", [cookie("a")]), at = try file(".", [cookie("b")])
        let work = try file("Work", [cookie("w")])
        let p = launch()
        for profile in p.profiles { stores.own(profile).refused = ["a", "b"] }
        await p.start()
        for profile in p.profiles where profile.name.hasPrefix("Profile") {
            await #expect(throws: (any Error).self) { try await p.remove(profile.id) }
            await #expect(throws: (any Error).self) { try await p.clear(profile.id) }
        }
        #expect(exists(above) && exists(at) && exists(root))
        #expect(!exists(work)) // moved to its own profile at launch
        #expect(p.profiles.map(\.name) == ["Default", "Profile", "Profile 2", "Work"])
    }

    @Test func aStoreInUseIsRemovedAtTheNextLaunch() async throws {
        let p = launch()
        let work = try p.add("Work")
        _ = await p.importCookies([cookie("w")], into: work.id)
        stores.inUse = [work.id]
        try await p.remove(work.id)
        #expect(p.profiles.map(\.name) == ["Default"])
        #expect(stores.jars[work.id]?.held.isEmpty == true) // signed out at once
        #expect(stores.removed.isEmpty)
        stores.inUse = []
        await launch().start()
        #expect(stores.removed == [work.id])
        #expect(launch().removals.isEmpty)
    }

    @Test func theLastProfileStaysAndTheDefaultMoves() async throws {
        let p = launch()
        let work = try p.add("Work")
        try await p.remove(p.defaultId)
        #expect(p.defaultId == work.id)
        try await p.remove(work.id)
        #expect(p.profiles == [work])
    }

    @Test func onlyTheAppReadsItsDataFolder() {
        #expect(BrowserProfiles.earlierFolder(bundleId: "com.ultra.fondation.mac.e2e", environment: [:]) == nil)
        #expect(BrowserProfiles.earlierFolder(bundleId: nil, environment: [:]) == nil)
        #expect(BrowserProfiles.earlierFolder(bundleId: "com.ultra.fondation.mac", environment: ["FONDATION_BROWSER_PROFILES": "/x"])?
            .path.hasSuffix("FondationUltra/BrowserProfiles") == true)
    }

    /// The fields of a cookie, through WebKit itself (a store in memory).
    @Test(.timeLimit(.minutes(1))) func webKitGivesTheCookieBack() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let sent = [cookie("a", "1"), cookie("s", "2", expires: nil),
                    ImportedCookie(domain: "host.example.com", name: "h", value: "x=y; z", path: "/p", expires: nil, secure: false, httpOnly: false)]
        let result = await CookieTransfer.put(Array(sent.prefix(2)), in: store.httpCookieStore, keepExisting: true)
        #expect(result == CookieTransfer.Result(stored: 2, missing: 0))
        let host = try #require(sent[2].httpCookie)
        #expect(host.domain == "host.example.com" && host.path == "/p" && !host.isSecure && !host.isHTTPOnly)
    }
}
#endif
