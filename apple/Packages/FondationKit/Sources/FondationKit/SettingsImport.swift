import Foundation

/// Une ligne du plan d'import des réglages (`/api/import/settings`).
public struct SettingsImportEntry: Identifiable, Sendable, Equatable {
    public let id: Int
    public let source: String
    public let sourceKey: String
    public let sourceValue: String
    /// `kv` | `mac_pref` | `ios_pref` | `provider` | `project` | `none`.
    public let target: String
    public let key: String
    public let value: String
    public let current: String
    /// `apply` | `unchanged` | `client` | `delegated` | `skipped` | `ui_state` | `no_equivalent`.
    public let status: String
    public let note: String
    /// Valeur brute (JSON) pour une préférence client.
    public let rawValueJSON: Data?
}

public struct SettingsImportPlan: Sendable {
    public let importId: String
    public let dryRun: Bool
    public let applied: Int
    public let backupFile: String?
    public let sourceDir: String
    public let entries: [SettingsImportEntry]

    public func count(_ status: String) -> Int { entries.filter { $0.status == status }.count }
}

enum ImportJSON {
    static func display(_ v: Any?) -> String {
        guard let v, !(v is NSNull) else { return "" }
        if let s = v as? String { return s }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return n.stringValue
        }
        guard JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed]) else { return "\(v)" }
        return String(decoding: d, as: UTF8.self)
    }

    static func plan(_ data: Data) -> SettingsImportPlan? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = o["entries"] as? [[String: Any]] else { return nil }
        let entries = rows.enumerated().map { i, r in
            SettingsImportEntry(
                id: i,
                source: r["source"] as? String ?? "",
                sourceKey: (r["source_key"] ?? r["t3_key"]) as? String ?? "",
                sourceValue: display(r["source_value"] ?? r["t3_value"]),
                target: r["target"] as? String ?? "none",
                key: r["key"] as? String ?? "",
                value: display(r["value"]),
                current: display(r["current"]),
                status: r["status"] as? String ?? "",
                note: r["note"] as? String ?? "",
                rawValueJSON: r["value"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
            )
        }
        return SettingsImportPlan(
            importId: o["import_id"] as? String ?? "",
            dryRun: o["dry_run"] as? Bool ?? true,
            applied: o["applied"] as? Int ?? 0,
            backupFile: o["backup_file"] as? String,
            sourceDir: (o["source_dir"] ?? o["t3_dir"]) as? String ?? "",
            entries: entries
        )
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// Plan d'import (dry run) ou import réel des réglages de l'hôte du démon. Avec le jeton du
    /// démon local (`daemonData`) : il refuse l'import réel et l'annulation sans lui.
    func importSettings(dryRun: Bool) async -> SettingsImportPlan? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/import/settings"))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["dry_run": dryRun])
        guard let (data, resp) = try? await daemonData(for: req),
              (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true else { return nil }
        return ImportJSON.plan(data)
    }

    /// Annule l'import : le démon restaure ses valeurs, l'app restaure ses préférences ensuite.
    /// Nombre de valeurs du démon restaurées, nil en cas d'échec.
    func undoSettingsImport() async -> Int? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/import/settings/undo"))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        guard let (data, resp) = try? await daemonData(for: req),
              (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (o["restored"] as? [Any])?.count ?? 0
    }
}

/// Préférences client publiées par l'import (KV `import.source.clientPrefs` du démon) :
/// appliquées une fois par import, après sauvegarde des valeurs précédentes ; une annulation
/// (`undo: true`) restaure cette sauvegarde.
public enum ImportedClientPrefs {
    public static let kvKey = "import.source.clientPrefs"
    public static let appliedKey = "fondation.settingsImport.appliedId"
    public static let backupKey = "fondation.settingsImport.backup"
    /// Keys written by older versions, moved once to the keys above.
    static let legacyKeys = [
        ("fondation.t3import.appliedId", appliedKey),
        ("fondation.t3import.backup", backupKey),
    ]

    /// Moves the values saved under the old keys, keeping a value already under a current key.
    static func migrateLegacyKeys(_ defaults: UserDefaults) {
        for (old, new) in legacyKeys {
            guard let v = defaults.object(forKey: old) else { continue }
            if defaults.object(forKey: new) == nil { defaults.set(v, forKey: new) }
            defaults.removeObject(forKey: old)
        }
    }
    /// Marque d'une clé absente avant l'import (supprimée à l'annulation).
    static let absent = "__fondation_absent__"

    /// `platform` : `mac` ou `ios`. Retourne le nombre de préférences écrites ou restaurées.
    @MainActor @discardableResult
    public static func sync(_ store: FondationStoreViewModel, platform: String, defaults: UserDefaults = .standard) async -> Int {
        migrateLegacyKeys(defaults)
        guard let data = await store.fetchKV(kvKey),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = o["import_id"] as? String, !id.isEmpty,
              defaults.string(forKey: appliedKey) != id else { return 0 }
        return apply(o, id: id, platform: platform, defaults: defaults)
    }

    public static func apply(_ o: [String: Any], id: String, platform: String, defaults: UserDefaults) -> Int {
        migrateLegacyKeys(defaults)
        var backup = defaults.dictionary(forKey: backupKey) ?? [:]
        var n = 0
        if o["undo"] as? Bool == true {
            for (k, v) in backup {
                if (v as? String) == absent { defaults.removeObject(forKey: k) } else { defaults.set(v, forKey: k) }
                n += 1
            }
            defaults.removeObject(forKey: backupKey)
        } else {
            let prefs = o[platform] as? [String: Any] ?? [:]
            for (k, v) in prefs where !(v is NSNull) {
                let cur = defaults.object(forKey: k)
                if let cur, (cur as AnyObject).isEqual(v) { continue }
                if backup[k] == nil { backup[k] = cur ?? absent }
                defaults.set(v, forKey: k)
                n += 1
            }
            defaults.set(backup, forKey: backupKey)
        }
        defaults.set(id, forKey: appliedKey)
        return n
    }
}
