import FondationKit
import Foundation

/// "Resume interrupted turns after restart" (default on). The daemon reads
/// `settings.continueAfterRestart`, or `settings.project.<id>.continueAfterRestart` for a project
/// override, when it boots (`crates/fondation-remote/src/restart_resume.rs`); iOS writes the same
/// keys. Older Mac builds kept the switch in UserDefaults only, where the daemon never saw it.
@MainActor @Observable
final class RestartResumeSetting {
    var on = RestartResume.settingDefault
    /// A value is stored on the environment (global or for the project), not the built-in default.
    var isSet = false

    static func key(_ project: String) -> String {
        project.isEmpty ? "settings.\(RestartResume.settingKey)"
            : "settings.project.\(project).\(RestartResume.settingKey)"
    }

    func load(_ store: FondationStoreViewModel, _ project: String) async {
        await migrateLegacyPref(store)
        let scopes = project.isEmpty ? [""] : ["", project]
        var value = RestartResume.settingDefault, set = false
        for scope in scopes {
            if let d = MacKV.cached(store, Self.key(scope)), let b = AgentBrowserAccessSetting.decode(d) { value = b; set = true }
        }
        on = value; isSet = set
        value = RestartResume.settingDefault; set = false
        for scope in scopes {
            switch await MacKV.read(store, Self.key(scope)) {
            case .value(let d): if let b = AgentBrowserAccessSetting.decode(d) { value = b; set = true }
            case .absent: break
            case .failed: return
            }
        }
        on = value; isSet = set
    }

    func set(_ store: FondationStoreViewModel, _ project: String, _ value: Bool) {
        on = value
        isSet = true
        MacKV.write(store, Self.key(project), value)
    }

    /// Copies an explicit "off" left by the old local switch to the daemon when the global key is
    /// still absent, then deletes the local value (once). A value already on the daemon wins.
    private func migrateLegacyPref(_ store: FondationStoreViewModel) async {
        let d = UserDefaults.standard
        guard AutoSettleSettings.legacyMigrationAllowed, d.object(forKey: Pref.continueAfterRestart) != nil else { return }
        let (code, _) = await store.fetchKVStatus(Self.key(""))
        if code == 404, !d.bool(forKey: Pref.continueAfterRestart) { MacKV.write(store, Self.key(""), false) }
        guard code == 404 || (200..<300).contains(code) else { return } // network failure: try again later
        d.removeObject(forKey: Pref.continueAfterRestart)
    }
}
