import Foundation
import Testing
@testable import FondationKit

@Suite struct MobilePreferencesTests {
    @Test func keysAreUniqueAndScoped() {
        let keys = MobilePref.allCases.map(\.key)
        #expect(Set(keys).count == keys.count)
        #expect(keys.allSatisfy { $0.hasPrefix("fondation.mobile.") })
    }

    @Test func migrateMovesTheFormerUsageKeyOnce() throws {
        let d = try #require(UserDefaults(suiteName: "MobilePreferencesTests.migrate"))
        d.removePersistentDomain(forName: "MobilePreferencesTests.migrate")
        d.set(true, forKey: MobilePref.legacyUsageShowUsed.key)
        MobilePref.migrate(d)
        #expect(d.object(forKey: MobilePref.usageShowUsed.key) as? Bool == true)
        #expect(d.object(forKey: MobilePref.legacyUsageShowUsed.key) == nil)
        // A value already under the current key wins over a former one.
        d.set(false, forKey: MobilePref.usageShowUsed.key)
        d.set(true, forKey: MobilePref.legacyUsageShowUsed.key)
        MobilePref.migrate(d)
        #expect(d.object(forKey: MobilePref.usageShowUsed.key) as? Bool == false)
        d.removePersistentDomain(forName: "MobilePreferencesTests.migrate")
    }

    @Test func migrateMovesTheFormerWordBreakKeyToTheSharedOne() throws {
        let d = try #require(UserDefaults(suiteName: "MobilePreferencesTests.wordBreak"))
        d.removePersistentDomain(forName: "MobilePreferencesTests.wordBreak")
        d.set(true, forKey: MobilePref.wordBreak.key)
        MobilePref.migrate(d)
        #expect(SharedPrefs.wrapsLines(d))
        #expect(d.object(forKey: MobilePref.wordBreak.key) == nil)
        // The shared value wins over a former one.
        d.set(false, forKey: SharedPrefs.wordWrap)
        d.set(true, forKey: MobilePref.wordBreak.key)
        MobilePref.migrate(d)
        #expect(!SharedPrefs.wrapsLines(d))
        d.removePersistentDomain(forName: "MobilePreferencesTests.wordBreak")
    }

    @Test func migrateDropsFontsThatWereNeverBundled() throws {
        let d = try #require(UserDefaults(suiteName: "MobilePreferencesTests.fonts"))
        d.removePersistentDomain(forName: "MobilePreferencesTests.fonts")
        d.set("dm-sans", forKey: MobilePref.font.key)
        d.set("meslo", forKey: MobilePref.monoFont.key)
        MobilePref.migrate(d)
        #expect(d.string(forKey: MobilePref.font.key) == "system")
        #expect(d.string(forKey: MobilePref.monoFont.key) == "system")
        d.set("serif", forKey: MobilePref.font.key)
        d.set("menlo", forKey: MobilePref.monoFont.key)
        MobilePref.migrate(d)
        #expect(d.string(forKey: MobilePref.font.key) == "serif")
        #expect(d.string(forKey: MobilePref.monoFont.key) == "menlo")
        d.removePersistentDomain(forName: "MobilePreferencesTests.fonts")
    }

    @Test func settingsShowThePointsOfAMessage() {
        #expect(MobilePref.messagePoints(baseFontSize: 16) == Double(ReadingMetrics.mobileMessage))
        #expect(MobilePref.messagePoints(baseFontSize: 20) == 21.25)
    }

    @Test func replyScaleFollowsTextSizeWithinItsRange() {
        #expect(MobilePref.replyScale(baseFontSize: 16) == 1)
        #expect(MobilePref.replyScale(baseFontSize: 20) == 1.25)
        #expect(MobilePref.replyScale(baseFontSize: 40) == 22.0 / 16)
        #expect(MobilePref.replyScale(baseFontSize: 2) == 11.0 / 16)
    }

    @Test func colorSchemeIsDarkByDefaultAndSystemFollowsTheDevice() {
        #expect(MobilePref.colorScheme(MobilePref.defaultColorScheme) == .dark)
        #expect(MobilePref.colorScheme("light") == .light)
        #expect(MobilePref.colorScheme("dark") == .dark)
        #expect(MobilePref.colorScheme("system") == nil)
        #expect(MobilePref.colorScheme("") == .dark)
    }

    // MARK: Writers and readers share one constant (UI audit iOS #7)

    /// Swift sources of the iOS app, or nil when the tests run without the app checkout.
    private static func appSources() -> [(name: String, text: String)]? {
        let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent() // FondationKitTests
            .deletingLastPathComponent().deletingLastPathComponent() // FondationKit
            .deletingLastPathComponent().deletingLastPathComponent() // apple
        let root = apple.appendingPathComponent("Apps/FondationMobile/Sources")
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        var out: [(String, String)] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            if let text = try? String(contentsOf: url, encoding: .utf8) { out.append((url.lastPathComponent, text)) }
        }
        return out.isEmpty ? nil : out
    }

    @Test func everyShownSettingHasAReaderOutsideSettings() throws {
        guard let files = Self.appSources() else { return }
        let readers = files.filter { !$0.name.hasPrefix("MobileSettings") }
        for pref in MobilePref.allCases where !MobilePref.hiddenControls.contains(pref) && !MobilePref.migrationOnly.contains(pref) {
            let token = "MobilePref.\(pref)"
            #expect(readers.contains { $0.text.contains(token) }, "\(pref.key) is written by Settings but no screen reads \(token)")
        }
    }

    @Test func noScreenSpellsAPreferenceKeyByHand() throws {
        guard let files = Self.appSources() else { return }
        for pref in MobilePref.allCases {
            let literal = "\"\(pref.key)\""
            let offenders = files.filter { $0.text.contains(literal) }.map(\.name)
            #expect(offenders.isEmpty, "\(offenders) spell \(literal): use MobilePref.\(pref).key")
        }
    }
}
