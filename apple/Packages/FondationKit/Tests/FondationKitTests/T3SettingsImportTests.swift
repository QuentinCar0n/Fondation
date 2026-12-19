import Foundation
import Testing
@testable import FondationKit

struct T3SettingsImportTests {
    private func defaults() -> UserDefaults {
        let name = "t3import-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func appliesOnceWithBackupAndUndoRestores() {
        let d = defaults()
        d.set(false, forKey: "pref.labs.boringSidebar")
        let payload: [String: Any] = ["undo": false, "mac": ["pref.labs.boringSidebar": true, "pref.appearance.glassOpacity": 65], "ios": ["x": 1]]
        #expect(T3ClientPrefs.apply(payload, id: "t3-1", platform: "mac", defaults: d) == 2)
        #expect(d.bool(forKey: "pref.labs.boringSidebar"))
        #expect(d.integer(forKey: "pref.appearance.glassOpacity") == 65)
        #expect(d.object(forKey: "x") == nil)
        // Idempotent: same values, nothing written.
        #expect(T3ClientPrefs.apply(payload, id: "t3-2", platform: "mac", defaults: d) == 0)
        #expect(T3ClientPrefs.apply(["undo": true], id: "undo-3", platform: "mac", defaults: d) == 2)
        #expect(d.bool(forKey: "pref.labs.boringSidebar") == false)
        #expect(d.object(forKey: "pref.appearance.glassOpacity") == nil)
        #expect(d.string(forKey: T3ClientPrefs.appliedKey) == "undo-3")
    }

    @Test func decodesPlan() throws {
        let json = #"{"t3_dir":"/x","import_id":"t3-9","dry_run":true,"applied":0,"entries":[{"source":"settings.json","t3_key":"defaultAutoPull","t3_value":true,"target":"kv","key":"settings.autoPullDefault","value":true,"current":null,"status":"apply","note":""}]}"#
        let p = try #require(T3JSON.plan(Data(json.utf8)))
        #expect(p.entries.count == 1)
        #expect(p.entries[0].value == "true")
        #expect(p.entries[0].current == "")
        #expect(p.count("apply") == 1)
    }
}
