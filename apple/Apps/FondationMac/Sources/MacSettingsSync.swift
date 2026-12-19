import FondationKit
import Foundation

// Réglages du démon sur Mac : mêmes règles que `MSServerPrefs` (iOS).
// - Cache local par démon : la dernière valeur connue s'affiche tout de suite.
// - Lecture : 2xx = valeur, 404 = défaut, échec réseau = on garde la valeur affichée.
// - Écriture : 3 essais ; en cas d'échec elle reste en attente et est rejouée au prochain chargement.
// - Une clé touchée pendant une lecture n'est jamais écrasée par la réponse.

/// KV du démon (`/api/kv/{key}`).
@MainActor
enum MacKV {
    enum Read { case value(Data), absent, failed }

    private static let cacheKey = "fondation.mac.kvCache"
    private static let pendingKey = "fondation.mac.kvPending"
    /// Clés écrites depuis le début de la lecture en cours.
    private static var touched: Set<String> = []

    private static func scope(_ store: FondationStoreViewModel) -> String { store.baseURL.absoluteString }
    private static func dict(_ k: String, _ store: FondationStoreViewModel) -> [String: Data] {
        (UserDefaults.standard.dictionary(forKey: k + "." + scope(store)) as? [String: Data]) ?? [:]
    }
    private static func put(_ k: String, _ store: FondationStoreViewModel, _ key: String, _ data: Data?) {
        var c = dict(k, store); c[key] = data
        UserDefaults.standard.set(c, forKey: k + "." + scope(store))
    }

    /// Dernière valeur connue (écrite ou lue), pour l'affichage immédiat.
    static func cached(_ store: FondationStoreViewModel, _ key: String) -> Data? { dict(cacheKey, store)[key] }

    static func cached<T: Decodable>(_ store: FondationStoreViewModel, _ key: String, as: T.Type) -> T? {
        cached(store, key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    /// Lecture. Une écriture en attente est d'abord rejouée et fait foi.
    static func read(_ store: FondationStoreViewModel, _ key: String) async -> Read {
        touched.remove(key)
        if let p = dict(pendingKey, store)[key] {
            if await store.putKV(key, json: p), dict(pendingKey, store)[key] == p { put(pendingKey, store, key, nil) }
            return .value(p)
        }
        let (code, data) = await store.fetchKVStatus(key)
        // L'utilisateur a changé la valeur pendant la lecture : sa valeur gagne.
        if touched.contains(key), let c = cached(store, key) { return .value(c) }
        if (200..<300).contains(code) { put(cacheKey, store, key, data); return .value(data) }
        if code == 404 { put(cacheKey, store, key, nil); return .absent }
        return .failed
    }

    /// Lecture décodée : `.some(v)` valeur, `.some(nil)` absente (défaut), `nil` échec (garder l'affichage).
    static func read<T: Decodable>(_ store: FondationStoreViewModel, _ key: String, as: T.Type) async -> T?? {
        switch await read(store, key) {
        case .value(let d): return .some(try? JSONDecoder().decode(T.self, from: d))
        case .absent: return .some(nil)
        case .failed: return nil
        }
    }

    /// Écriture : cache, file d'attente persistante, 3 essais.
    static func write(_ store: FondationStoreViewModel, _ key: String, _ data: Data) {
        touched.insert(key)
        // Variables des fournisseurs : pas de copie en clair des valeurs dans le cache (SEC2),
        // la prochaine lecture y met la version masquée du démon.
        put(cacheKey, store, key, key.hasPrefix("provider-env.") ? nil : data)
        put(pendingKey, store, key, data)
        Task { @MainActor in
            for attempt in 0..<3 {
                if await store.putKV(key, json: data) {
                    // Une écriture plus récente a pu la remplacer : ne retirer que la nôtre.
                    if dict(pendingKey, store)[key] == data { put(pendingKey, store, key, nil) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(600 * (attempt + 1)))
            }
        }
    }

    static func write<T: Encodable>(_ store: FondationStoreViewModel, _ key: String, _ value: T) {
        write(store, key, (try? JSONEncoder().encode(value)) ?? Data())
    }

    /// Suppression (surcharge de projet remise à l'héritage) : cache et file vidés, puis DELETE.
    static func remove(_ store: FondationStoreViewModel, _ key: String) async {
        touched.insert(key)
        put(cacheKey, store, key, nil)
        put(pendingKey, store, key, nil)
        await store.deleteKV(key)
    }
}

/// `ServerSettings` (`/api/settings`) : cache local, modifications acceptées avant le premier
/// chargement, écriture avec 3 essais et champs en attente rejoués après le prochain chargement.
@MainActor
enum MacServerSettings {
    private static let cacheKey = "fondation.mac.serverSettingsCache"
    private static let pendingKey = "fondation.mac.serverSettingsPending"
    private static var memory: [String: ServerSettings] = [:]
    /// Modifications faites avant tout chargement et sans cache : appliquées au premier chargement.
    private static var early: [(inout ServerSettings) -> Void] = []
    /// Valeur voulue tant que des champs sont en attente : un rafraîchissement ailleurs dans l'app
    /// (`refreshSettings`) ne doit pas faire revenir l'interrupteur en arrière.
    private static var desired: [String: ServerSettings] = [:]
    private static var restored: Set<String> = []

    private static func scope(_ store: FondationStoreViewModel) -> String { store.baseURL.absoluteString }

    static func cached(_ store: FondationStoreViewModel) -> ServerSettings? {
        let k = scope(store)
        if let m = memory[k] { return m }
        guard let d = UserDefaults.standard.data(forKey: cacheKey + "." + k),
              let s = try? JSONDecoder().decode(ServerSettings.self, from: d) else { return nil }
        memory[k] = s
        return s
    }

    private static func remember(_ store: FondationStoreViewModel, _ s: ServerSettings) {
        memory[scope(store)] = s
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: cacheKey + "." + scope(store)) }
    }

    /// Champs JSON modifiés et pas encore confirmés par le démon.
    private static func pending(_ store: FondationStoreViewModel) -> [String: Any] {
        guard let d = UserDefaults.standard.data(forKey: pendingKey + "." + scope(store)),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    private static func setPending(_ store: FondationStoreViewModel, _ p: [String: Any]) {
        let k = pendingKey + "." + scope(store)
        if p.isEmpty { UserDefaults.standard.removeObject(forKey: k); return }
        if let d = try? JSONSerialization.data(withJSONObject: p) { UserDefaults.standard.set(d, forKey: k) }
    }

    private static func json(_ s: ServerSettings) -> [String: Any] {
        guard let d = try? JSONEncoder().encode(s), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    private static func merged(_ s: ServerSettings, _ fields: [String: Any]) -> ServerSettings {
        guard !fields.isEmpty else { return s }
        var o = json(s)
        for (k, v) in fields { o[k] = v }
        guard let d = try? JSONSerialization.data(withJSONObject: o),
              let r = try? JSONDecoder().decode(ServerSettings.self, from: d) else { return s }
        return r
    }

    /// Valeur affichée : réglages chargés, sinon dernier cache, sinon défaut.
    static func value<T>(_ store: FondationStoreViewModel, _ kp: WritableKeyPath<ServerSettings, T>, fallback: T) -> T {
        let k = scope(store)
        if !restored.contains(k) {
            // Premier accès : des champs en attente d'une session précédente redeviennent la valeur voulue.
            restored.insert(k)
            let p = pending(store)
            if !p.isEmpty, let base = store.settings ?? cached(store) { desired[k] = merged(base, p) }
        }
        if let d = desired[k] { return d[keyPath: kp] }
        if let s = store.settings { return s[keyPath: kp] }
        return cached(store)?[keyPath: kp] ?? fallback
    }

    static func set<T>(_ store: FondationStoreViewModel, _ kp: WritableKeyPath<ServerSettings, T>, _ v: T) {
        guard var s = desired[scope(store)] ?? store.settings ?? cached(store) else {
            early.append { $0[keyPath: kp] = v }
            return
        }
        let before = json(s)
        s[keyPath: kp] = v
        let after = json(s)
        var p = pending(store)
        for (k, nv) in after where !((before[k] as AnyObject?)?.isEqual(nv) ?? false) { p[k] = nv }
        setPending(store, p)
        store.settings = s
        desired[scope(store)] = s
        remember(store, s)
        save(store, s)
    }

    private static func save(_ store: FondationStoreViewModel, _ s: ServerSettings) {
        Task { @MainActor in
            for attempt in 0..<3 {
                if await store.saveSettingsChecked(s) {
                    // Retirer les champs confirmés qui n'ont pas changé depuis.
                    let sent = json(s)
                    var p = pending(store)
                    for (k, v) in sent where (p[k] as AnyObject?)?.isEqual(v) ?? false { p.removeValue(forKey: k) }
                    setPending(store, p)
                    if p.isEmpty { desired[scope(store)] = nil }
                    if let cur = store.settings { remember(store, cur) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(600 * (attempt + 1)))
            }
        }
    }

    /// Chargement : lit le démon, garde l'affichage en cas d'échec, puis rejoue les champs en attente.
    static func load(_ store: FondationStoreViewModel) async {
        let ok = await store.refreshSettingsChecked()
        guard var s = desired[scope(store)] ?? store.settings ?? cached(store) else { return }
        var p = pending(store)
        s = merged(s, p)
        if !early.isEmpty {
            let before = json(s)
            early.forEach { $0(&s) }
            early = []
            for (k, nv) in json(s) where !((before[k] as AnyObject?)?.isEqual(nv) ?? false) { p[k] = nv }
            setPending(store, p)
        }
        store.settings = s
        restored.insert(scope(store))
        desired[scope(store)] = p.isEmpty ? nil : s
        remember(store, s)
        if ok && !p.isEmpty { save(store, s) }
    }
}

/// Worktrees page rows the daemon reads when it creates a worktree
/// (crates/fondation-remote/src/worktree_repositories/settings.rs). The Mac keeps the shown value
/// in its `Pref` key and sends it to the KV row `settings.<name>`, or `settings.project.<id>.<name>`
/// for a project override. "Worktree location" has no project override in the daemon: it always
/// goes to the environment row.
@MainActor
enum MacWorktreePrefs {
    struct Entry {
        /// Local `Pref` key that holds the shown value.
        let pref: String
        /// Daemon setting name (`settings.<name>`).
        let name: String
        let perProject: Bool
    }

    static let location = Entry(pref: Pref.worktreeLocation, name: "worktreeLocation", perProject: false)
    static let fromRemote = Entry(pref: Pref.worktreeFromRemote, name: "worktreeFromRemote", perProject: true)
    static let branchPrefix = Entry(pref: Pref.worktreeBranchPrefix, name: "branchNamePrefix", perProject: true)
    static let all = [location, fromRemote, branchPrefix]

    private static let sentKey = "fondation.mac.worktreePrefsSent"

    static func key(_ e: Entry, project: String) -> String {
        e.perProject && !project.isEmpty ? ProjectOverrideIndex.key(e.name, project) : "settings.\(e.name)"
    }

    static func write<T: Encodable>(_ store: FondationStoreViewModel, _ e: Entry, project: String, _ value: T) {
        if e.perProject { ProjectOverrideIndex.shared.noteWrite([e.name], project) }
        MacKV.write(store, key(e, project: project), value)
    }

    /// Value for the scope: the project's override, else the environment's, else `fallback`.
    /// `nil` when the daemon could not be read (the page keeps what it shows).
    static func load<T: Codable>(_ store: FondationStoreViewModel, _ e: Entry, project: String, fallback: T) async -> T? {
        if e.perProject, !project.isEmpty {
            switch await MacKV.read(store, ProjectOverrideIndex.key(e.name, project), as: T.self) {
            case .some(.some(let v)): return v
            case .some(.none): break
            case .none: return nil
            }
        }
        switch await MacKV.read(store, "settings.\(e.name)", as: T.self) {
        case .some(.some(let v)): return v
        case .some(.none): return fallback
        case .none: return nil
        }
    }

    /// Values chosen on this Mac while the daemon did not read them yet: sent once to the
    /// environment rows the daemon does not have, so the page does not reset them to the default.
    static func sendEarlierValues(_ store: FondationStoreViewModel) async {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: sentKey) else { return }
        var done = true
        for e in all {
            guard let local = defaults.object(forKey: e.pref) else { continue }
            switch await MacKV.read(store, "settings.\(e.name)") {
            case .absent:
                if let s = local as? String {
                    MacKV.write(store, "settings.\(e.name)", s)
                } else if let b = local as? Bool {
                    MacKV.write(store, "settings.\(e.name)", b)
                }
            case .value: break
            case .failed: done = false
            }
        }
        if done { defaults.set(true, forKey: sentKey) }
    }
}
