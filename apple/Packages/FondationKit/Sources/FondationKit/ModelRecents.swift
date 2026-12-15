import Foundation
import Observation

/// Derniers modèles choisis dans le sélecteur (plus récent d'abord), partagés par le Mac et l'iPhone :
/// la liste vit dans le KV du démon (`/api/kv/pref.models.recent`, tableau JSON d'ids du sélecteur,
/// clés `ComposerSendTarget.key`), avec une copie locale pour l'affichage hors connexion.
@Observable
@MainActor
public final class ModelRecents {
    public static let shared = ModelRecents()
    public static let kvKey = "pref.models.recent"
    /// Ids gardés ; chaque sélecteur en montre moins (trois, hors favoris).
    public static let limit = 8
    static let cacheKey = "fondation.modelRecents"
    /// Ancienne clé iOS (`@AppStorage`, ids séparés par des virgules), reprise une fois.
    static let legacyMobileKey = "fondation.mobile.recentModels"

    public private(set) var ids: [String]
    @ObservationIgnored private weak var store: FondationStoreViewModel?
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.stringArray(forKey: Self.cacheKey) {
            ids = saved
        } else {
            ids = (defaults.string(forKey: Self.legacyMobileKey) ?? "")
                .split(separator: ",").map(String.init).prefix(Self.limit).map { $0 }
        }
    }

    /// `id` en tête, sans doublon, `limit` au plus.
    public static func pushed(_ id: String, into list: [String]) -> [String] {
        Array(([id] + list.filter { $0 != id }).prefix(limit))
    }

    /// Les `count` premiers récents présents dans `available`, hors `excluding` (favoris, masqués).
    public func visible(available: [String], excluding: [String] = [], count: Int = 3) -> [String] {
        let have = Set(available), skip = Set(excluding)
        return Array(ids.filter { have.contains($0) && !skip.contains($0) }.prefix(count))
    }

    /// Note un modèle validé dans le sélecteur et l'écrit dans le KV du démon.
    public func record(_ id: String) {
        guard !id.isEmpty else { return }
        set(Self.pushed(id, into: ids))
        guard let store else { return }
        let list = ids
        Task { _ = await store.putKV(Self.kvKey, json: (try? JSONEncoder().encode(list)) ?? Data("[]".utf8)) }
    }

    /// Relit la liste du démon (source commune Mac et iPhone). Clé absente : le démon reçoit la liste locale.
    public func sync(_ store: FondationStoreViewModel) async {
        self.store = store
        let (code, data) = await store.fetchKVStatus(Self.kvKey)
        if (200..<300).contains(code), let remote = try? JSONDecoder().decode([String].self, from: data) {
            set(Array(remote.prefix(Self.limit)))
        } else if code == 404, !ids.isEmpty {
            _ = await store.putKV(Self.kvKey, json: (try? JSONEncoder().encode(ids)) ?? Data("[]".utf8))
        }
    }

    /// Relit le KV du démon déjà lié (ouverture d'un sélecteur sans accès au store).
    public func refresh() async {
        if let store { await sync(store) }
    }

    private func set(_ list: [String]) {
        guard list != ids else { return }
        ids = list
        defaults.set(list, forKey: Self.cacheKey)
    }
}
