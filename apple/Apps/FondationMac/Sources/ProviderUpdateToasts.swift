import FondationKit
import Foundation

/// Toasts T3 au lancement après la mise à jour d'un fournisseur : "<Provider> updated: <version>"
/// ("New sessions will use the updated provider.") ou "<Provider> <version> update failed".
/// Fondation compare les versions des fournisseurs à celles du lancement précédent.
/// `FONDATION_PROVIDER_VERSIONS_BEFORE="id=version,id=version"` simule le lancement précédent (rien n'est enregistré).
@MainActor
enum ProviderUpdateToasts {
    private static let key = "fondation.providerVersions"

    static func run(store: FondationStoreViewModel) async {
        for _ in 0..<40 where store.providers.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        guard !store.providers.isEmpty else { return }
        let simulated = ProcessInfo.processInfo.environment["FONDATION_PROVIDER_VERSIONS_BEFORE"]
        let before: [String: String] = simulated.map(parse) ?? (UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:])
        var updated: [ProviderInstanceStatus] = [], failed: [ProviderInstanceStatus] = []
        for p in store.providers {
            guard let old = before[p.instanceId] else { continue }
            // Disponible avec une nouvelle version : mis à jour. Indisponible depuis le lancement précédent : échec.
            if p.available { if let v = p.version, v != old { updated.append(p) } } else { failed.append(p) }
        }
        if updated.count == 1, let p = updated.first {
            ToastCenter.shared.show(.success, "\(p.label) updated: \(p.version ?? "")", description: "New sessions will use the updated provider.")
        } else if updated.count > 1 {
            ToastCenter.shared.show(.success, "\(list(updated.map(\.label))) updated", description: "New sessions will use the updated providers.")
        }
        for p in failed {
            ToastCenter.shared.show(.error, p.version.map { "\(p.label) \($0) update failed" } ?? "\(p.label) update failed")
        }
        if simulated == nil {
            var now = before
            for p in store.providers { if let v = p.version { now[p.instanceId] = v } }
            UserDefaults.standard.set(now, forKey: key)
        }
    }

    private static func parse(_ s: String) -> [String: String] {
        Dictionary(s.split(separator: ",").compactMap { kv -> (String, String)? in
            let p = kv.split(separator: "=", maxSplits: 1).map(String.init)
            return p.count == 2 ? (p[0], p[1]) : nil
        }, uniquingKeysWith: { $1 })
    }

    /// "A", "A and B", "A, B, and C" (comme T3).
    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + ", and " + names.last!
        }
    }
}
