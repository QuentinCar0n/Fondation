import SwiftUI
import FondationKit

// Réglages sur plusieurs environnements, parité T3 iOS :
// - SettingsServerControlsRouteScreen.tsx MixedValuesLabel : « Mixed », libellé d'accessibilité
//   « Selected environments use different values » (ou « Selected project checkouts use different values »
//   quand un projet est filtré), affiché quand uniformMobileSetting ne trouve pas une valeur commune.
// - ThreadSettingsSections.tsx AutoSettleSettingsRows : section « Across environments »,
//   « Auto-settle defaults differ », liste des environnements qui diffèrent, « Apply auto-settle defaults ».
// Cibles : l'environnement connecté (store) plus chaque environnement enregistré qui répond
// (MobileEnvironmentStore), quand le filtre vaut « All connected environments ». Les autres
// environnements sont lus et écrits par HTTP direct (/api/settings, /api/kv), comme le store.

/// Un environnement enregistré autre que celui du store, avec ses réglages lus.
struct MSRemoteTarget: Identifiable, Equatable {
    let id: String
    let label: String
    let url: URL
    var settings: ServerSettings?
    var kv: [String: Data] = [:]
}

@MainActor
@Observable
final class MSSettingsTargets {
    static let shared = MSSettingsTargets()
    private(set) var remotes: [MSRemoteTarget] = []
    private(set) var loading = false
    /// T3 useSettingsWriter : « <environnement>: <erreur> » par écriture refusée, réunies dans
    /// l'alerte « Could not save settings ».
    var saveFailure: String?

    private func report(_ failures: [String]) {
        guard !failures.isEmpty else { return }
        saveFailure = failures.joined(separator: "\n\n")
    }

    private func failure(_ t: MSRemoteTarget, _ response: URLResponse?, _ error: Error?) -> String {
        if let error { return "\(t.label): \(FondationErrorText.describe(error))" }
        return "\(t.label): HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
    }

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 4
        return URLSession(configuration: c)
    }()

    /// Recharge les autres environnements joignables et les clés KV demandées.
    func load(store: FondationStoreViewModel, keys: [String]) async {
        guard MSFilter.shared.allEnvironments else { remotes = []; return }
        let current = store.baseURL.absoluteString
        let saved = MobileEnvironmentStore.shared.saved.filter { $0.url != current && $0.url != current + "/" }
        loading = true
        var out: [MSRemoteTarget] = []
        for env in saved {
            guard let url = URL(string: env.url) else { continue }
            guard let (d, r) = try? await DaemonClient.shared.data(from: url.appendingPathComponent("api/settings"), via: session),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let s = try? JSONDecoder().decode(ServerSettings.self, from: d) else { continue }
            var t = MSRemoteTarget(id: env.id, label: env.label, url: url, settings: s)
            for k in keys {
                if let (kd, kr) = try? await DaemonClient.shared.data(from: url.appendingPathComponent("api/kv/settings.\(k)"), via: session),
                   (kr as? HTTPURLResponse)?.statusCode == 200 { t.kv[k] = kd }
            }
            out.append(t)
        }
        remotes = out
        loading = false
    }

    // MARK: Lecture

    /// T3 uniformMobileSetting sur un champ de ServerSettings : nil quand les cibles diffèrent.
    func uniform<V: Equatable>(_ local: V?, _ field: (ServerSettings) -> V) -> (value: V?, mixed: Bool) {
        guard let local else { return (nil, false) }
        let mixed = remotes.contains { $0.settings.map(field).map { $0 != local } ?? false }
        return (mixed ? nil : local, mixed)
    }

    /// Valeur KV d'une cible, décodée comme le fait MSServerPrefs (défaut si absente).
    func kvBool(_ t: MSRemoteTarget, _ key: String, default d: Bool) -> Bool {
        t.kv[key].flatMap { try? JSONDecoder().decode(Bool.self, from: $0) } ?? d
    }

    func kvString(_ t: MSRemoteTarget, _ key: String, default d: String) -> String {
        t.kv[key].flatMap { try? JSONDecoder().decode(String.self, from: $0) } ?? d
    }

    // MARK: Écriture (« writeToAll »)

    func writeSettings(_ change: (inout ServerSettings) -> Void) async {
        var failures: [String] = []
        for i in remotes.indices {
            guard var s = remotes[i].settings else { continue }
            change(&s)
            var req = URLRequest(url: remotes[i].url.appendingPathComponent("api/settings"))
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONEncoder().encode(s)
            do {
                let (d, r) = try await DaemonClient.shared.data(for: req, via: session)
                if (r as? HTTPURLResponse)?.statusCode == 200, let saved = try? JSONDecoder().decode(ServerSettings.self, from: d) {
                    remotes[i].settings = saved
                } else { failures.append(failure(remotes[i], r, nil)) }
            } catch { failures.append(failure(remotes[i], nil, error)) }
        }
        report(failures)
    }

    func writeKV(_ key: String, json: Data) async {
        var failures: [String] = []
        for i in remotes.indices { if let f = await putKV(key, json: json, at: i) { failures.append(f) } }
        report(failures)
    }

    /// One environment only: a per-environment row (Source control providers · <environment>).
    func writeKV(_ key: String, json: Data, targetId: String) async {
        guard let i = remotes.firstIndex(where: { $0.id == targetId }) else { return }
        if let f = await putKV(key, json: json, at: i) { report([f]) }
    }

    /// The target as last read or written, not a stale copy kept by a view.
    func remote(_ id: String) -> MSRemoteTarget? { remotes.first { $0.id == id } }

    private func putKV(_ key: String, json: Data, at i: Int) async -> String? {
        let target = remotes[i]
        var req = URLRequest(url: target.url.appendingPathComponent("api/kv/settings.\(key)"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = json
        do {
            let (_, r) = try await DaemonClient.shared.data(for: req, via: session)
            guard (200..<300).contains((r as? HTTPURLResponse)?.statusCode ?? 0) else { return failure(target, r, nil) }
            if let j = remotes.firstIndex(where: { $0.id == target.id }) { remotes[j].kv[key] = json }
            return nil
        } catch { return failure(target, nil, error) }
    }
}

/// T3 MixedValuesLabel.
struct MSMixedValuesLabel: View {
    let projectSelected: Bool
    var body: some View {
        Text("Mixed")
            .font(MSType.footnote)
            .foregroundStyle(T3M.muted)
            .padding(.horizontal, MSMetrics.hig.textInset)
            .accessibilityLabel(projectSelected ? "Selected project checkouts use different values" : "Selected environments use different values")
    }
}

/// T3 « Across environments » (AutoSettleSettingsRows) : environnements dont les réglages auto-settle
/// diffèrent de la référence (l'environnement connecté), et bouton qui leur applique ceux de la référence.
struct MSAutoSettleAcrossEnvironments: View {
    @Bindable var store: FondationStoreViewModel
    let prefs: MSServerPrefs
    @State private var targets = MSSettingsTargets.shared
    @State private var applying = false

    private var mergedKey: String { msScopedKey("autoSettleMerged") }
    private var daysKey: String { msScopedKey("autoSettleAfterDays") }

    private var mismatches: [MSRemoteTarget] {
        let merged = prefs.values[mergedKey] ?? true
        let days = prefs.strings[daysKey] ?? String(msAutoSettleDefaultDays)
        return targets.remotes.filter {
            targets.kvBool($0, mergedKey, default: true) != merged
                || targets.kvString($0, daysKey, default: String(msAutoSettleDefaultDays)) != days
        }
    }

    var body: some View {
        let list = mismatches
        if prefs.loaded, !list.isEmpty {
            MSSection("Across environments") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Auto-settle defaults differ").font(MSType.body).foregroundStyle(T3M.fg)
                    Text(list.map(\.label).joined(separator: ", ")).font(MSType.footnote).foregroundStyle(T3M.muted)
                    Button {
                        applying = true
                        let merged = prefs.values[mergedKey] ?? true
                        let days = prefs.strings[daysKey] ?? String(msAutoSettleDefaultDays)
                        Task {
                            await targets.writeKV(mergedKey, json: (try? JSONEncoder().encode(merged)) ?? Data())
                            await targets.writeKV(daysKey, json: (try? JSONEncoder().encode(days)) ?? Data())
                            applying = false
                        }
                    } label: {
                        Text("Apply auto-settle defaults")
                            .font(.scaled(15, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(T3M.chipStrong)
                            .clipShape(RoundedRectangle(cornerRadius: MSMetrics.innerRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(applying)
                    .accessibilityLabel("Apply auto-settle defaults")
                }
                .padding(MSMetrics.innerPad)
            }
        }
    }
}
