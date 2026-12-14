import SwiftUI
import FondationKit

// Politique gérée d'un environnement (T3 iOS SettingsServerControlsRouteScreen.tsx : managedSubtitle
// « <sous-titre> Managed by <org>. », ManagedPolicyNotice « Some settings are managed by <org> and cannot be
// changed here. »). Source : GET /api/managed-policy de fondationd (self_update.rs), fichier de politique posé
// sur la machine par l'administrateur. Le démon refuse aussi l'écriture des réglages verrouillés (HTTP 403).

struct MSManagedPolicyDoc: Decodable, Equatable {
    let organization: String
    let lockedSettings: [String]
    /// T3 ManagedPolicySummary.supportUrl : rangée « Get help from <org> » du détail d'environnement.
    var supportUrl: String? = nil
    /// T3 ManagedPolicySummary.limits : capacités coupées (valeur false), ex. « webhookTasks ».
    var deniedCapabilities: Set<String> = []

    enum CodingKeys: String, CodingKey { case organization, lockedSettings, supportUrl, limits }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(organization: String, lockedSettings: [String], supportUrl: String? = nil, deniedCapabilities: Set<String> = []) {
        self.organization = organization
        self.lockedSettings = lockedSettings
        self.supportUrl = supportUrl
        self.deniedCapabilities = deniedCapabilities
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        organization = try c.decode(String.self, forKey: .organization)
        lockedSettings = try c.decodeIfPresent([String].self, forKey: .lockedSettings) ?? []
        supportUrl = try c.decodeIfPresent(String.self, forKey: .supportUrl)
        if let limits = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: .limits) {
            deniedCapabilities = Set(limits.allKeys.filter { (try? limits.decode(Bool.self, forKey: $0)) == false }.map(\.stringValue))
        }
    }
}

@Observable
@MainActor
final class MSManagedPolicy {
    static let shared = MSManagedPolicy()
    var policy: MSManagedPolicyDoc?

    func load(_ store: FondationStoreViewModel) async {
        guard let (d, r) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/managed-policy")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return }
        policy = try? JSONDecoder().decode(MSManagedPolicyDoc.self, from: d)
    }

    /// T3 managedCapabilityDenial : « <org>'s policy does not allow webhook tasks. » quand la limite vaut false.
    func denial(_ capability: String) -> String? {
        guard let p = policy, p.deniedCapabilities.contains(capability) else { return nil }
        switch capability {
        case "webhookTasks": return "\(p.organization)'s policy does not allow webhook tasks."
        default: return "\(p.organization)'s policy does not allow \(capability)."
        }
    }

    func locked(_ key: String) -> Bool { policy?.lockedSettings.contains(key) ?? false }

    /// T3 managedSettingReason : « Managed by <org>. »
    func reason(_ key: String) -> String? { locked(key) ? policy.map { "Managed by \($0.organization)." } : nil }

    /// T3 managedSubtitle : le sous-titre garde son explication et dit qui gère le réglage.
    func subtitle(_ key: String, _ subtitle: String) -> String {
        reason(key).map { "\(subtitle) \($0)" } ?? subtitle
    }
}

/// « Some settings are managed by <org> and cannot be changed here. »
struct MSManagedPolicyNotice: View {
    @Bindable var store: FondationStoreViewModel
    @State private var managed = MSManagedPolicy.shared

    var body: some View {
        // Vue toujours présente (hauteur nulle sans politique) pour que le chargement parte à l'ouverture.
        VStack(spacing: 0) {
            if let p = managed.policy, !p.lockedSettings.isEmpty {
                Text("Some settings are managed by \(p.organization) and cannot be changed here.")
                    .font(MSType.footnote).foregroundStyle(T3M.muted)
                    .padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .task { await managed.load(store) }
    }
}

/// T3 SettingsEnvironmentDetailRouteScreen : SettingsActionRow « Get help from <org> » (icône questionmark.bubble),
/// affichée seulement quand la politique gérée donne une supportUrl ; ouvre l'adresse dans le navigateur.
struct MSManagedSupportRow: View {
    @Bindable var store: FondationStoreViewModel
    @State private var managed = MSManagedPolicy.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if let p = managed.policy, let raw = p.supportUrl, let url = URL(string: raw),
               ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                MSActionRow(icon: "questionmark.bubble", label: "Get help from \(p.organization)", separated: true, chevron: false) {
                    openURL(url)
                }
            }
        }
        .task { await managed.load(store) }
    }
}

/// T3 : « Managed by <org> » sous la version de l'environnement.
struct MSManagedByLine: View {
    @Bindable var store: FondationStoreViewModel
    @State private var managed = MSManagedPolicy.shared

    var body: some View {
        Group {
            if let p = managed.policy {
                Text("Managed by \(p.organization)").font(MSType.footnote).foregroundStyle(T3M.muted)
            }
        }
        .task { await managed.load(store) }
    }
}
