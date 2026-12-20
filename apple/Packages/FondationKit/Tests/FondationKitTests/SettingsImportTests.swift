import Foundation
import Testing
@testable import FondationKit

struct SettingsImportTests {
    private func defaults() -> UserDefaults {
        let name = "settings-import-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func appliesOnceWithBackupAndUndoRestores() {
        let d = defaults()
        d.set(false, forKey: "pref.labs.boringSidebar")
        let payload: [String: Any] = ["undo": false, "mac": ["pref.labs.boringSidebar": true, "pref.appearance.glassOpacity": 65], "ios": ["x": 1]]
        #expect(ImportedClientPrefs.apply(payload, id: "import-1", platform: "mac", defaults: d) == 2)
        #expect(d.bool(forKey: "pref.labs.boringSidebar"))
        #expect(d.integer(forKey: "pref.appearance.glassOpacity") == 65)
        #expect(d.object(forKey: "x") == nil)
        // Idempotent: same values, nothing written.
        #expect(ImportedClientPrefs.apply(payload, id: "import-2", platform: "mac", defaults: d) == 0)
        #expect(ImportedClientPrefs.apply(["undo": true], id: "undo-3", platform: "mac", defaults: d) == 2)
        #expect(d.bool(forKey: "pref.labs.boringSidebar") == false)
        #expect(d.object(forKey: "pref.appearance.glassOpacity") == nil)
        #expect(d.string(forKey: ImportedClientPrefs.appliedKey) == "undo-3")
    }

    @Test func decodesPlan() throws {
        let json = #"{"source_dir":"/x","import_id":"import-9","dry_run":true,"applied":0,"entries":[{"source":"settings.json","source_key":"defaultAutoPull","source_value":true,"target":"kv","key":"settings.autoPullDefault","value":true,"current":null,"status":"apply","note":""}]}"#
        let p = try #require(ImportJSON.plan(Data(json.utf8)))
        #expect(p.sourceDir == "/x")
        #expect(p.entries[0].sourceKey == "defaultAutoPull")
        #expect(p.entries[0].sourceValue == "true")
        #expect(p.count("apply") == 1)
    }

    @Test func legacyKeysMoveOnceAndCurrentKeysWin() {
        let d = defaults()
        d.set("old-id", forKey: "fondation.t3import.appliedId")
        d.set(["k": 1], forKey: "fondation.t3import.backup")
        d.set(["k": 2], forKey: ImportedClientPrefs.backupKey)
        ImportedClientPrefs.migrateLegacyKeys(d)
        #expect(d.string(forKey: ImportedClientPrefs.appliedKey) == "old-id")
        #expect(d.dictionary(forKey: ImportedClientPrefs.backupKey)?["k"] as? Int == 2)
        #expect(d.object(forKey: "fondation.t3import.appliedId") == nil)
        #expect(d.object(forKey: "fondation.t3import.backup") == nil)
    }

    @Test func decodesPlanFromAnOlderDaemon() throws {
        let json = #"{"t3_dir":"/x","import_id":"t3-9","dry_run":true,"applied":0,"entries":[{"source":"settings.json","t3_key":"defaultAutoPull","t3_value":true,"target":"kv","key":"settings.autoPullDefault","value":true,"current":null,"status":"apply","note":""}]}"#
        let p = try #require(ImportJSON.plan(Data(json.utf8)))
        #expect(p.entries.count == 1)
        #expect(p.entries[0].value == "true")
        #expect(p.entries[0].current == "")
        #expect(p.count("apply") == 1)
    }
}
