import Foundation
import SwiftUI

// Politique locale gérée (T3 managedPolicy). Le démon lit le fichier ou le profil MDM, applique chaque
// règle et publie un résumé sur GET /api/policy (managed_policy.rs) : organisation, réglages
// verrouillés, limites, et les phrases exactes de T3 (« Acme limits threads to Full access. »,
// « Acme's policy does not allow webhook tasks. »). Les apps affichent ces phrases telles quelles,
// avec un cadenas « Managed by <org> ». Sans politique : rien ne s'affiche.

public struct ManagedPolicySummary: Decodable, Equatable, Sendable {
    public let managed: Bool
    public let organization: String?
    public let supportUrl: String?
    public let lockedSettings: [String]
    public let maxRuntimeMode: String?
    public let allowedDrivers: [String]?
    public let messages: [String: String]
    public let invalid: Bool
    public let error: String?

    enum CodingKeys: String, CodingKey { case managed, organization, supportUrl, lockedSettings, limits, messages, invalid, error }
    enum LimitKeys: String, CodingKey { case maxRuntimeMode, providers }
    enum ProviderKeys: String, CodingKey { case allowedDrivers }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        organization = try c.decodeIfPresent(String.self, forKey: .organization)
        managed = try c.decodeIfPresent(Bool.self, forKey: .managed) ?? (organization != nil)
        supportUrl = try c.decodeIfPresent(String.self, forKey: .supportUrl)
        lockedSettings = try c.decodeIfPresent([String].self, forKey: .lockedSettings) ?? []
        messages = try c.decodeIfPresent([String: String].self, forKey: .messages) ?? [:]
        invalid = try c.decodeIfPresent(Bool.self, forKey: .invalid) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
        if let l = try? c.nestedContainer(keyedBy: LimitKeys.self, forKey: .limits) {
            maxRuntimeMode = try l.decodeIfPresent(String.self, forKey: .maxRuntimeMode)
            allowedDrivers = (try? l.nestedContainer(keyedBy: ProviderKeys.self, forKey: .providers))
                .flatMap { try? $0.decodeIfPresent([String].self, forKey: .allowedDrivers) }
        } else {
            maxRuntimeMode = nil
            allowedDrivers = nil
        }
    }
}

@MainActor
@Observable
public final class ManagedPolicyModel {
    public static let shared = ManagedPolicyModel()
    public var summary: ManagedPolicySummary?
    @ObservationIgnored public private(set) var baseURL: URL?
    @ObservationIgnored private var loadedAt: Date?

    public init() {}

    /// Recharge au plus toutes les 10 s (le démon relit le fichier à chaque changement).
    public func load(_ base: URL? = nil, force: Bool = false) async {
        if let base { baseURL = base }
        let url = baseURL ?? FondationStoreViewModel.defaultBaseURL
        if !force, let t = loadedAt, Date().timeIntervalSince(t) < 10 { return }
        loadedAt = Date()
        guard let (d, r) = try? await URLSession.shared.data(from: url.appendingPathComponent("api/policy")) else { return }
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 || code == 503 else { return }
        summary = try? JSONDecoder().decode(ManagedPolicySummary.self, from: d)
    }

    public var organization: String? { summary?.managed == true ? summary?.organization : nil }

    /// T3 managedCapabilityDenial (`webhookTasks`, `worktreeLayoutCommands`, `browserCookieImport`,
    /// `previewTunnel`, `remoteClients`, `connect`, `linkedEnvironments`), `updates`, `nightly`.
    public func denial(_ key: String) -> String? {
        guard let s = summary, s.managed else { return nil }
        if s.invalid { return s.error }
        return s.messages[key]
    }

    /// T3 managedRuntimeModeDenial : mode Fondation (`supervised`, `auto_accept_edits`, `auto`, `full_access`).
    public func runtimeDenial(_ mode: String) -> String? {
        guard let s = summary, s.managed, let ceiling = s.maxRuntimeMode else { return nil }
        let order = ["approval-required", "auto-accept-edits", "auto", "full-access"]
        let wire = ["supervised": "approval-required", "auto_accept_edits": "auto-accept-edits", "auto": "auto", "full_access": "full-access"][mode] ?? mode
        guard let m = order.firstIndex(of: wire), let c = order.firstIndex(of: ceiling), m > c else { return nil }
        return s.messages["maxRuntimeMode"]
    }

    /// Message du plafond, même quand le mode choisi est permis (« Acme limits threads to Full access. »).
    public var ceilingMessage: String? { summary?.managed == true ? summary?.messages["maxRuntimeMode"] : nil }

    /// T3 isManagedSettingPath, plus le dernier segment (clés KV Fondation).
    public func locked(_ path: String) -> Bool {
        guard let s = summary, s.managed else { return false }
        let leaf = path.split(separator: ".").last.map(String.init) ?? path
        return s.lockedSettings.contains { l in
            l == path || l.hasPrefix(path + ".") || path.hasPrefix(l + ".") || l == leaf || l.split(separator: ".").last.map(String.init) == leaf
        }
    }

    /// « Managed by <org>. »
    public func lockedReason(_ path: String) -> String? {
        guard locked(path), let org = organization else { return nil }
        return "Managed by \(org)."
    }
}

/// Cadenas « Managed by <org> » (réglage verrouillé).
public struct ManagedLockBadge: View {
    let organization: String
    @Environment(\.colorScheme) private var scheme

    public init(organization: String) { self.organization = organization }

    public var body: some View {
        Label("Managed by \(organization)", systemImage: "lock.fill")
            .font(.system(size: 11, weight: .medium))
            .labelStyle(.titleAndIcon)
            .foregroundStyle(T3.textMuted(scheme))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .policySurface(Capsule(style: .continuous), fallback: T3.pill(scheme), border: T3.hairline(scheme))
            .accessibilityLabel("Managed by \(organization)")
    }
}

/// Note d'une capacité refusée : cadenas et phrase exacte de T3. Rien quand la politique la permet.
/// `key` : clé de `messages` (`webhookTasks`, `maxRuntimeMode`, `updates`…).
public struct ManagedPolicyNote: View {
    let key: String
    var base: URL?
    @State private var model = ManagedPolicyModel.shared
    @Environment(\.colorScheme) private var scheme

    public init(_ key: String, base: URL? = nil) {
        self.key = key
        self.base = base
    }

    public var body: some View {
        Group {
            if let message = key == "maxRuntimeMode" ? model.ceilingMessage : model.denial(key) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "lock.fill").font(.system(size: 10, weight: .semibold))
                    Text(message).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12))
                .foregroundStyle(T3.textMuted(scheme))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .policySurface(RoundedRectangle(cornerRadius: 10, style: .continuous), fallback: T3.pill(scheme), border: T3.hairline(scheme))
                .accessibilityIdentifier("managed-policy-\(key)")
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .task { await model.load(base) }
    }
}

extension View {
    /// Liquid Glass, sauf pour les captures hors écran (ImageRenderer ne dessine pas le verre).
    @ViewBuilder
    func policySurface<S: Shape>(_ shape: S, fallback: Color, border: Color) -> some View {
        if ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] != nil {
            self.background(fallback, in: shape).overlay(shape.stroke(border, lineWidth: 1))
        } else {
            self.fondationGlass(shape, fallback: fallback, border: border)
        }
    }
}
