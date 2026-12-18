import FondationKit
import SwiftUI
import UIKit
import AVFoundation

// [ios-screens] Connexion, parité T3 iOS (apps/mobile/src/features/connection) :
// - LinkedEnvironmentsSection.tsx : "Linked from <env>", état de chaque lien (Reachable, Not answering right now., Expired…).
// - LinkSeveralEnvironments.tsx : "Link several machines to <env>…", feuille "Link several environments",
//   section "Machines", Select all / Select none, "What agents here may do there", Link N machines, Done / Cancel.
//   Fondation : le code d'appairage est demandé à chaque machine choisie (GET /api/pair) puis le lien est écrit
//   sur l'environnement courant (POST /api/peers). Le secret n'est jamais gardé, affiché ni journalisé.
// - ConnectionDiagnosisDetails.tsx : sauts "This device" / "T3 Code on <host>" (✓, ✕ · Failed, – · Not checked),
//   "What to try", faits, "Copy diagnostics".
// - ConnectionEnvironmentRow.tsx : "Retrying · attempt N", ConnectionTraceId.tsx : "Trace ID:" copiable.
// - ConnectionsNewRouteScreen.tsx : "Camera access needed" / "Open Settings" / Cancel, "Invalid QR code".

// MARK: - Sonde d'un environnement enregistré (santé directe, pas de relais T3 Connect)

@MainActor
@Observable
final class MobileScreensEnvironmentProbe {
    static let shared = MobileScreensEnvironmentProbe()

    struct Result: Equatable {
        var ok: Bool
        var httpStatus: Int?
        var detail: String?
        var attempt: Int
        var traceId: String
        var version: String?
    }

    private(set) var results: [String: Result] = [:]

    func probe(_ url: String) async {
        guard let base = URL(string: url) else { return }
        var req = URLRequest(url: base.appendingPathComponent("api/health"))
        req.timeoutInterval = 4
        let previous = results[url]
        let trace = String(UUID().uuidString.prefix(8)).lowercased()
        do {
            let (d, r) = try await DaemonClient.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            let version = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["version"] as? String
            if code == 200 {
                results[url] = Result(ok: true, httpStatus: code, detail: nil, attempt: 0, traceId: trace, version: version)
            } else {
                results[url] = Result(ok: false, httpStatus: code, detail: "HTTP \(code)",
                                      attempt: (previous?.attempt ?? 0) + 1, traceId: trace, version: version)
            }
        } catch {
            results[url] = Result(ok: false, httpStatus: nil, detail: error.localizedDescription,
                                  attempt: (previous?.attempt ?? 0) + 1, traceId: trace, version: nil)
        }
    }
}

// MARK: - Diagnostic (ConnectionDiagnosisDetails.tsx)

struct MobileScreensConnectionDiagnosis: Equatable {
    struct Hop: Equatable { let label: String; let result: String } // ok | failed | unchecked
    let headline: String
    let hops: [Hop]
    let steps: [String]
    let facts: [(String, String)]

    static func == (a: Self, b: Self) -> Bool { a.headline == b.headline && a.hops == b.hops && a.steps == b.steps }

    /// Route directe seulement (Fondation n'a pas de relais) : sauts "This device" puis "T3 Code on <host>".
    static func make(host: String, result: MobileScreensEnvironmentProbe.Result, offline: Bool) -> Self {
        let deviceFailed = offline
        let headline: String
        let steps: [String]
        let checkHost = "On \(host), check Settings > Sharing & access or run `fondationd status`."
        if deviceFailed {
            headline = "This device is offline"
            steps = ["Connect this device to the internet. Fondation reconnects on its own."]
        } else if let code = result.httpStatus, code == 401 || code == 403 {
            headline = "This device does not have permission to access \(host)"
            steps = ["This device's sign-in to \(host) expired or was revoked. Pair it again with a new pairing link from \(host).", "Retry. If it keeps failing, copy the diagnostics."]
        } else if result.httpStatus != nil {
            headline = "Fondation on \(host) sent an unexpected answer"
            steps = ["Open or restart Fondation on \(host).", checkHost]
        } else {
            headline = "Fondation on \(host) did not answer"
            steps = ["Make sure \(host) is awake and online.", checkHost]
        }
        let hops = [
            Hop(label: "This device", result: deviceFailed ? "failed" : "ok"),
            Hop(label: "Fondation on \(host)", result: deviceFailed ? "unchecked" : "failed"),
        ]
        var facts: [(String, String)] = []
        facts.append(("Cause", deviceFailed ? "offline" : result.httpStatus == nil ? "timeout" : "invalid_response"))
        if let s = result.httpStatus { facts.append(("HTTP status", "\(s)")) }
        if result.attempt > 0 { facts.append(("Attempts", "\(result.attempt)")) }
        facts.append(("Route", "Direct"))
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String { facts.append(("App version", v)) }
        if let v = result.version { facts.append(("Host version", v)) }
        if let d = result.detail { facts.append(("Error", d)) }
        facts.append(("Trace ID", result.traceId))
        return .init(headline: headline, hops: hops, steps: steps, facts: facts)
    }

    func text(host: String) -> String {
        let mark = ["ok": "ok", "failed": "FAILED", "unchecked": "not checked"]
        return ([host, headline] + hops.map { "\($0.label): \(mark[$0.result] ?? $0.result)" }
                + steps.enumerated().map { "\($0.offset + 1). \($0.element)" }
                + facts.map { "\($0.0): \($0.1)" }).joined(separator: "\n")
    }
}

struct MobileScreensConnectionDiagnosisDetails: View {
    let host: String
    let diagnosis: MobileScreensConnectionDiagnosis
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(diagnosis.hops, id: \.label) { hop in
                    Text(hop.result == "failed" ? "✕  \(hop.label) · Failed"
                         : hop.result == "unchecked" ? "–  \(hop.label) · Not checked" : "✓  \(hop.label)")
                        .font(.system(size: 14))
                        .foregroundStyle(hop.result == "failed" ? T3M.danger : T3M.muted)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("What to try").font(.system(size: 14, weight: .bold)).foregroundStyle(T3M.fg)
                ForEach(Array(diagnosis.steps.enumerated()), id: \.offset) { i, step in
                    Text("\(i + 1). \(step)").font(.system(size: 14)).foregroundStyle(T3M.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(diagnosis.facts.map { "\($0.0): \($0.1)" }.joined(separator: "\n"))
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.muted)
                .textSelection(.enabled)
            Button {
                UIPasteboard.general.string = diagnosis.text(host: host)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy diagnostics", systemImage: "doc.on.doc")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(T3M.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy diagnostics")
        }
    }
}

/// ConnectionTraceId.tsx : " Trace ID: <id>" souligné en pointillés, copie au toucher (ou appui long).
struct MobileScreensTraceId: View {
    let traceId: String
    var danger = false
    var longPress = false

    var body: some View {
        HStack(spacing: 4) {
            Text("Trace ID:").foregroundStyle(danger ? T3M.danger : T3M.muted)
            Text(traceId)
                .underline(pattern: .dot)
                .foregroundStyle(danger ? T3M.danger : T3M.muted)
                .onTapGesture { if !longPress { copy() } }
                .onLongPressGesture { if longPress { copy() } }
                .accessibilityLabel("Copy trace ID \(traceId)")
                .accessibilityHint(longPress ? "Long press to copy the trace ID" : "Copies the trace ID")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(named: "Copy trace ID") { copy() }
        }
        .font(.system(size: 12))
    }

    private func copy() {
        UIPasteboard.general.string = traceId
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}

// MARK: - Bloc de détails d'un environnement enregistré (dans la ligne dépliée)

/// Diagnostic sous la ligne d'un environnement quand il ne répond pas (ConnectionEnvironmentRow.tsx 156-178, 257).
extension MobileScreensEnvironmentProbe {
    /// ConnectionEnvironmentRow.tsx : quand un diagnostic existe, son titre remplace le libellé "Connecting".
    func hasDiagnosis(_ url: String, active: Bool, connected: Bool) -> Bool {
        active && !connected && results[url].map { !$0.ok } == true
    }
}

struct MobileScreensEnvironmentStatus: View {
    let env: MobileSavedEnvironment
    let active: Bool
    let connected: Bool
    var expanded = false
    private let probe = MobileScreensEnvironmentProbe.shared

    private var host: String { env.label }

    var body: some View {
        let result = probe.results[env.url]
        // Conteneur toujours présent : un `Group` vide n'apparaît jamais, sa `.task` ne partait pas
        // et la ligne restait sur "Connecting…" sans diagnostic.
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if active && !connected, let result, !result.ok {
                let diagnosis = MobileScreensConnectionDiagnosis.make(host: host, result: result, offline: false)
                VStack(alignment: .leading, spacing: 6) {
                    Text(diagnosis.headline).font(.system(size: 12)).foregroundStyle(T3M.danger)
                    if result.attempt > 0 {
                        Text("Retrying · attempt \(result.attempt)").font(.system(size: 12)).foregroundStyle(T3M.muted)
                    }
                    MobileScreensTraceId(traceId: result.traceId, danger: true, longPress: true)
                    if expanded {
                        MobileScreensConnectionDiagnosisDetails(host: host, diagnosis: diagnosis).padding(.top, 6)
                    }
                }
            }
        }
        .task(id: "\(env.url)|\(active)|\(connected)") {
            guard active, !connected else { return }
            while !Task.isCancelled {
                await probe.probe(env.url)
                try? await Task.sleep(for: .seconds(5))
                if probe.results[env.url]?.ok == true { break }
            }
        }
    }
}

// MARK: - Liens (LinkedEnvironmentsSection.tsx + LinkSeveralEnvironments.tsx)

/// PeerLink lu avec le champ `access` (le modèle FondationKit l'ignore).
struct MobileScreensPeer: Decodable, Identifiable, Equatable {
    let environmentId: String
    let name: String
    let endpoint: String
    let status: String
    let linkedAtMs: Int64
    let access: String?
    var id: String { environmentId }
    enum CodingKeys: String, CodingKey {
        case environmentId = "environment_id", name, endpoint, status
        case linkedAtMs = "linked_at_ms", access
    }
}

enum MobileScreensLinkAccess: String, CaseIterable, Identifiable {
    case readOnly = "read-only", supervised = "approval-required", autoEdits = "auto-accept-edits", auto, full = "full-access"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .readOnly: "Read only"
        case .supervised: "Supervised"
        case .autoEdits: "Auto-accept edits"
        case .auto: "Auto"
        case .full: "Full access"
        }
    }
    var description: String {
        switch self {
        case .readOnly: "Read projects and threads. Cannot start, message or change anything."
        case .supervised: "Ask before commands and file changes."
        case .autoEdits: "Auto-approve edits, ask before other actions."
        case .auto: "Supported providers approve routine actions; others still ask."
        case .full: "Allow commands and edits without prompts."
        }
    }
}

@MainActor
@Observable
final class MobileScreensLinks {
    enum State: Equatable { case idle, loading, loaded, failed(String) }
    var state: State = .idle
    var peers: [MobileScreensPeer] = []
    /// Santé de chaque lien (endpoint) : nil = jamais vérifié.
    var reachable: [String: Bool] = [:]

    func refresh(base: URL) async {
        if peers.isEmpty { state = .loading }
        do {
            var req = URLRequest(url: base.appendingPathComponent("api/peers"))
            req.timeoutInterval = 8
            let (d, r) = try await DaemonClient.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { state = .failed("HTTP \(code)"); return }
            peers = try JSONDecoder().decode([MobileScreensPeer].self, from: d)
            state = .loaded
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        for p in peers {
            guard let u = URL(string: p.endpoint.replacingOccurrences(of: "wss://", with: "https://")
                .replacingOccurrences(of: "ws://", with: "http://")) else { reachable[p.endpoint] = false; continue }
            var req = URLRequest(url: u.appendingPathComponent("api/health"))
            req.timeoutInterval = 3
            let ok = ((try? await DaemonClient.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
            reachable[p.endpoint] = ok
        }
    }
}

struct MobileScreensLinkedEnvironmentsSection: View {
    let base: URL
    let environmentLabel: String
    let links: MobileScreensLinks
    var store: FondationStoreViewModel? = nil
    /// Machine liée à connecter depuis cet appareil (feuille d'ajout préremplie).
    @State private var connecting: MobileScreensLinkPeerTarget?

    var body: some View {
        Group {
            if links.state == .loaded, !links.peers.isEmpty {
                MSSection("Linked from \(environmentLabel)") {
                    ForEach(Array(links.peers.enumerated()), id: \.element.id) { i, p in
                        if i > 0 { MSSeparator() }
                        let ok = links.reachable[p.endpoint]
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name).font(.system(size: 16, weight: .bold)).foregroundStyle(T3M.fg)
                            Text(p.status == "expired" ? "Expired. Link it again with a new pairing code."
                                 : ok == false ? "Not answering right now." : "Reachable")
                                .font(.system(size: 12))
                                .foregroundStyle(ok == false || p.status == "expired" ? T3M.danger : T3M.muted)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .contentShape(Rectangle())
                        .onTapGesture { if store != nil { connecting = .init(label: p.name, address: p.endpoint.replacingOccurrences(of: "wss://", with: "https://").replacingOccurrences(of: "ws://", with: "http://")) } }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(store != nil ? .isButton : [])
                    }
                }
            }
        }
        .sheet(item: $connecting) { t in
            if let store { MobileAddEnvironmentSheet(store: store, linkedLabel: t.label, linkedAddress: t.address) }
        }
    }
}

struct MobileScreensLinkPeerTarget: Identifiable {
    var id: String { address }
    let label: String
    let address: String
}

/// Bouton "Link several machines to <env>…" : affiché quand l'app connaît au moins deux autres machines.
struct MobileScreensLinkSeveralAction: View {
    @Bindable var store: FondationStoreViewModel
    let environmentLabel: String
    let links: MobileScreensLinks
    @State private var open = false

    var body: some View {
        let others = MobileEnvironmentStore.shared.saved.filter { $0.url != store.baseURL.absoluteString }
        if store.isConnected && others.count >= 2 {
            Button { open = true } label: {
                Text("Link several machines to \(environmentLabel)…")
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(T3M.groupedCard, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
            .sheet(isPresented: $open) {
                MobileScreensLinkSeveralSheet(store: store, machines: others, links: links)
                    .presentationDetents([.large])
            }
        }
    }
}

struct MobileScreensLinkSeveralSheet: View {
    @Bindable var store: FondationStoreViewModel
    let machines: [MobileSavedEnvironment]
    let links: MobileScreensLinks
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var access: MobileScreensLinkAccess = .supervised
    @State private var outcomes: [String: Outcome] = [:]
    @State private var linking: Set<String> = []
    /// Endpoint de chaque machine connue de l'environnement courant (déjà liée).
    @State private var machineEnv: [String: String] = [:]

    enum Outcome: Equatable { case linked, failed(String) }

    private var busy: Bool { !linking.isEmpty }

    private func blocked(_ m: MobileSavedEnvironment) -> String? {
        switch links.state {
        case .loading, .idle: return "Not known yet whether it is linked"
        case .failed: return "Not known yet whether it is linked"
        case .loaded:
            if let env = machineEnv[m.id], links.peers.contains(where: { $0.environmentId == env }) { return "Already linked" }
            if links.peers.contains(where: { normalize($0.endpoint) == normalize(m.url) }) { return "Already linked" }
            return nil
        }
    }

    private var selectable: [MobileSavedEnvironment] {
        machines.filter { blocked($0) == nil && outcomes[$0.id] != .linked }
    }
    private var chosen: [MobileSavedEnvironment] { selectable.filter { selected.contains($0.id) } }
    private var allChosen: Bool { !selectable.isEmpty && chosen.count == selectable.count }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Agents here can then launch, message and wait on threads on each machine you pick. Each appears under Authorized clients in that machine's Sharing & access, where it can be revoked.")
                        .font(.system(size: 14)).foregroundStyle(T3M.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if machines.isEmpty {
                        Text("This app knows no other machines. Add them under Environments first.")
                            .font(.system(size: 14)).foregroundStyle(T3M.muted)
                    } else {
                        if links.state == .loading {
                            Text("Checking which machines are already linked…").font(.system(size: 14)).foregroundStyle(T3M.muted)
                        } else if case .failed(let e) = links.state {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Could not check which machines are already linked, so none can be picked: \(e)")
                                    .font(.system(size: 14)).foregroundStyle(T3M.danger)
                                Button("Retry") { Task { await links.refresh(base: store.baseURL) } }
                                    .buttonStyle(.bordered)
                            }
                        }
                        MSSection("Machines") {
                            ForEach(Array(machines.enumerated()), id: \.element.id) { i, m in
                                if i > 0 { MSSeparator() }
                                machineRow(m)
                            }
                        }
                        Button(allChosen ? "Select none" : "Select all") {
                            selected = allChosen ? [] : Set(selectable.map(\.id))
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(T3M.primary)
                        .disabled(busy || selectable.isEmpty)
                    }
                    MSSection("What agents here may do there") {
                        ForEach(Array(MobileScreensLinkAccess.allCases.enumerated()), id: \.element.id) { i, c in
                            MSChoice(label: c.label, description: c.description, selected: c == access,
                                     separated: i > 0, disabled: busy) { access = c }
                        }
                    }
                    if !outcomes.isEmpty && !busy {
                        let linked = outcomes.values.filter { $0 == .linked }.count
                        let failed = outcomes.count - linked
                        Text(failed == 0 ? (linked == 1 ? "Linked 1 machine." : "Linked \(linked) machines.")
                             : "Linked \(linked) of \(outcomes.count). The ones that failed stay selected, so you can try them again.")
                            .font(.system(size: 14)).foregroundStyle(T3M.muted)
                    }
                    Button { Task { await submit() } } label: {
                        Text(busy ? "Linking…" : chosen.count == 1 ? "Link 1 machine" : "Link \(chosen.count) machines")
                            .font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(T3M.primary.opacity(busy || chosen.isEmpty ? 0.4 : 1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || chosen.isEmpty)
                    Button { dismiss() } label: {
                        Text(outcomes.isEmpty ? "Cancel" : "Done")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(T3M.groupedCard, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
                .padding(20)
            }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle("Link several environments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close Link several environments")
                        .disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .mobileColorScheme()
        .task { await links.refresh(base: store.baseURL); await resolveMachineIds() }
    }

    private func machineRow(_ m: MobileSavedEnvironment) -> some View {
        let outcome = outcomes[m.id]
        let block = blocked(m)
        let available = block == nil && outcome != .linked
        let checked = available && selected.contains(m.id)
        let status: String? = linking.contains(m.id) ? "Linking…"
            : outcome == .linked ? "Linked"
            : { if case .failed(let e) = outcome { return e } else { return block } }()
        return Button {
            if selected.contains(m.id) { selected.remove(m.id) } else { selected.insert(m.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer").font(.system(size: 17)).foregroundStyle(T3M.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.label).font(.system(size: 18)).foregroundStyle(available ? T3M.fg : T3M.muted).lineLimit(1)
                    if let status {
                        Text(status).font(.system(size: 14))
                            .foregroundStyle({ if case .failed = outcome { return T3M.danger } else { return T3M.muted } }())
                    }
                }
                Spacer(minLength: 0)
                if checked {
                    Image(systemName: "checkmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.primary)
                }
            }
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy || !available)
        .accessibilityLabel(m.label)
        .accessibilityHint(status ?? "")
        .accessibilityAddTraits(checked ? [.isButton, .isSelected] : .isButton)
    }

    private func normalize(_ s: String) -> String {
        var t = s.lowercased()
        for p in ["https://", "http://", "wss://", "ws://"] where t.hasPrefix(p) { t.removeFirst(p.count) }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// environment_id de chaque machine (GET /api/health ne le donne pas : GET /api/pair, secret ignoré).
    private func resolveMachineIds() async {
        for m in machines {
            guard let payload = await pairing(m) else { continue }
            machineEnv[m.id] = payload.env
        }
    }

    private struct Pairing { let env: String; let endpoint: String; let pk: String }

    /// Demande un code d'appairage à la machine. Seuls l'identité et l'adresse sont gardées.
    private func pairing(_ m: MobileSavedEnvironment) async -> Pairing? {
        guard let base = URL(string: m.url), var comps = URLComponents(url: base.appendingPathComponent("api/pair"), resolvingAgainstBaseURL: false) else { return nil }
        if let host = base.host { comps.queryItems = [URLQueryItem(name: "host", value: host)] }
        guard let u = comps.url else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 6
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let p = obj["payload"] as? [String: Any],
              let env = p["environment_id"] as? String else { return nil }
        let endpoint = (p["endpoint"] as? String) ?? m.url
        return Pairing(env: env, endpoint: endpoint, pk: (p["host_pubkey_b64"] as? String) ?? "")
    }

    private func submit() async {
        guard !busy, !chosen.isEmpty else { return }
        let batch = chosen
        linking = Set(batch.map(\.id))
        for m in batch {
            let outcome: Outcome
            if let p = await pairing(m) {
                if p.env == store.shell?.environment.environmentId {
                    outcome = .failed("Another environment answered")
                } else {
                    let body: [String: Any] = [
                        "environment_id": p.env, "name": m.label, "endpoint": p.endpoint,
                        "host_pubkey_b64": p.pk, "status": "paired",
                        "linked_at_ms": Int64(Date().timeIntervalSince1970 * 1000), "access": access.rawValue,
                    ]
                    var req = URLRequest(url: store.baseURL.appendingPathComponent("api/peers"))
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
                    req.timeoutInterval = 8
                    let ok = ((try? await DaemonClient.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
                    outcome = ok ? .linked : .failed("Could not link")
                    if ok { machineEnv[m.id] = p.env }
                }
            } else {
                outcome = .failed("Could not get a pairing code there")
            }
            outcomes[m.id] = outcome
            linking.remove(m.id)
        }
        linking = []
        await links.refresh(base: store.baseURL)
        await store.refreshAdminData()
        // Ce qui a échoué reste choisi : relancer ne réessaie que ceux-là.
        selected = Set(outcomes.compactMap { k, v in v == .linked ? nil : k })
    }
}

/// Bloc de fin de l'écran Environments (ConnectionsRouteScreen.tsx 121-133) pour l'environnement connecté.
struct MobileScreensEnvironmentLinks: View {
    @Bindable var store: FondationStoreViewModel
    @State private var links = MobileScreensLinks()

    var body: some View {
        let label = store.shell?.environment.name ?? store.baseURL.host ?? "this environment"
        VStack(alignment: .leading, spacing: 0) {
            if store.isConnected {
                MobileScreensLinkedEnvironmentsSection(base: store.baseURL, environmentLabel: label, links: links, store: store)
                    .padding(.top, 8)
                MobileScreensLinkSeveralAction(store: store, environmentLabel: label, links: links)
            }
        }
        .task(id: "\(store.baseURL.absoluteString)|\(store.isConnected)") {
            if store.isConnected { await links.refresh(base: store.baseURL) }
        }
    }
}

// MARK: - Caméra (ConnectionsNewRouteScreen.tsx 160-195)

/// Demande l'accès caméra avant le scanner. Refus : alerte "Camera access needed" (Open Settings / Cancel).
struct MobileScreensCameraGate: ViewModifier {
    @Binding var scanning: Bool
    @State private var denied = false

    func body(content: Content) -> some View {
        content
            .onChange(of: scanning) { _, on in
                guard on else { return }
                // Preuve robot : FONDATION_CAMERA_DENIED=1 simule un refus (le simulateur n'a pas de caméra).
                let simulatedDenial = UserDefaults.standard.bool(forKey: "FONDATION_CAMERA_DENIED")
                switch simulatedDenial ? .denied : AVCaptureDevice.authorizationStatus(for: .video) {
                case .denied, .restricted:
                    scanning = false
                    denied = true
                case .notDetermined:
                    // Bloc appelé sur une file quelconque : `@Sendable` pour qu'il n'hérite pas du main actor (sinon plantage Swift 6).
                    AVCaptureDevice.requestAccess(for: .video) { @Sendable ok in
                        Task { @MainActor in if !ok { scanning = false; denied = true } }
                    }
                default: break
                }
            }
            .alert("Camera access needed", isPresented: $denied) {
                Button("Cancel", role: .cancel) { }
                Button("Open Settings") {
                    if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                }
            } message: {
                Text("Camera access was denied for this app. Open Settings to enable it.")
            }
    }
}

extension View {
    func mobileScreensCameraGate(_ scanning: Binding<Bool>) -> some View { modifier(MobileScreensCameraGate(scanning: scanning)) }
}
