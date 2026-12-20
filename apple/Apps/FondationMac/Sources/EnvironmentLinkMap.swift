import SwiftUI
import Network
import UniformTypeIdentifiers
import FondationKit

// T3 EnvironmentsMap, EnvironmentsMapDetails, LinkSeveralEnvironments, LinkAccessPicker :
// la carte des liens entre machines. Ce Mac à gauche, les machines qu'il lie à droite, les machines
// connues seulement par un lien plus loin. Chaque flèche est un lien (qui lie qui, à quel accès),
// lu sur ce démon (`/api/peers`) et sur chaque machine liée à travers lui (`/api/peers/{id}/links`).
// Glisser le « + » d'une machine sur une autre les lie ; Link several… lie d'un coup.

/// Lien d'une machine vers une autre, tel que la machine qui lie le garde.
struct MachineLinkRecord: Decodable, Identifiable, Equatable, Sendable {
    var id: String { environmentId }
    let environmentId: String
    let name: String
    let endpoint: String
    let status: String
    let linkedAtMs: Int64
    let access: String?

    enum CodingKeys: String, CodingKey {
        case environmentId = "environment_id"
        case name, endpoint, status, access
        case linkedAtMs = "linked_at_ms"
    }
}

/// Niveaux d'accès d'un lien (T3 LINK_ACCESS_CHOICES), du plus faible au plus fort.
enum MachineLinkAccess {
    static let levels: [(value: String, label: String, detail: String)] = [
        ("read-only", "Read only", "Reads threads and files. Changes nothing."),
        ("approval-required", "Ask first", "Asks before running commands or editing files."),
        ("auto-accept-edits", "Accept edits", "Edits files on its own, asks before commands."),
        ("auto", "Auto", "Works on its own within its sandbox."),
        ("full-access", "Full access", "Runs commands and edits files without asking"),
    ]
    static func label(_ v: String?) -> String { levels.first { $0.value == v }?.label ?? "Full access" }
}

/// État des liens qu'une machine liée garde elle-même.
enum MachineLinksState: Equatable {
    case loading
    case loaded([MachineLinkRecord])
    case notConnected
    case failed(String)
}

struct MachineEdge: Identifiable, Hashable {
    var id: String { from + ">" + to }
    let from: String
    let to: String
    let access: String?
}

struct MachineNode: Identifiable, Hashable {
    enum Kind { case this, peer, target }
    let id: String
    let name: String
    let kind: Kind
    let status: String
    let endpoint: String
}

@MainActor
@Observable
final class MachineLinksModel {
    var outgoing: [String: MachineLinksState] = [:]
    var relay: String?
    var offline = false
    @ObservationIgnored private var monitor: NWPathMonitor?

    func startNetworkWatch() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let off = path.status != .satisfied
            Task { @MainActor in self?.offline = off }
        }
        m.start(queue: DispatchQueue(label: "fondation.linkmap.path"))
        monitor = m
    }

    func load(store: FondationStoreViewModel) async {
        let base = store.baseURL
        for p in store.peers where outgoing[p.environmentId] == nil { outgoing[p.environmentId] = .loading }
        await withTaskGroup(of: (String, MachineLinksState).self) { group in
            for p in store.peers {
                let id = p.environmentId
                group.addTask { (id, await Self.fetchLinks(base: base, envId: id)) }
            }
            for await (id, st) in group { outgoing[id] = st }
        }
        let status = await AccountStore.daemonCloudStatus(daemon: base)
        relay = (status?["relay"] as? String) ?? "offline"
    }

    nonisolated static func fetchLinks(base: URL, envId: String) async -> MachineLinksState {
        let url = base.appendingPathComponent("api/peers/\(envId)/links")
        guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return .notConnected }
        if code == 502 || code == 404 { return .notConnected }
        struct Page: Decodable { let links: [MachineLinkRecord] }
        guard code == 200, let page = try? JSONDecoder().decode(Page.self, from: data) else {
            return .failed(String(data: data, encoding: .utf8) ?? "HTTP \(code)")
        }
        return .loaded(page.links)
    }

    /// Demande à `source` (machine liée) de lier `target` (`nil` : ce Mac, à l'adresse `endpoint`).
    nonisolated static func link(base: URL, source: String, target: String?, endpoint: String, access: String, name: String) async -> String? {
        var body: [String: Any] = ["access": access]
        if let target { body["target"] = target } else { body["endpoint"] = endpoint; body["name"] = name }
        return await post(base.appendingPathComponent("api/peers/\(source)/link-back"), body)
    }

    nonisolated static func unlink(base: URL, source: String, target: String) async -> String? {
        await post(base.appendingPathComponent("api/peers/\(source)/unlink"), ["target": target])
    }

    /// Lien de ce Mac vers `peer`, renouvelé avec un autre accès.
    nonisolated static func renew(base: URL, peer: PeerLink, access: String) async -> String? {
        await post(base.appendingPathComponent("api/peers"), [
            "environment_id": peer.environmentId, "name": peer.name, "endpoint": peer.endpoint,
            "host_pubkey_b64": peer.hostPubkeyB64, "status": peer.status,
            "linked_at_ms": Int64(Date().timeIntervalSince1970 * 1000), "access": access,
        ])
    }

    /// `nil` si la requête a réussi, sinon la raison lisible.
    nonisolated private static func post(_ url: URL, _ body: [String: Any]) async -> String? {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return "This app could not reach its environment." }
        if (200..<300).contains(code) { return nil }
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        switch obj?["error"] as? String {
        case "unreachable": return "The machine did not answer."
        case "refused": return (obj?["detail"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "The machine refused the link."
        case "not_linked": return "This Mac does not link to that machine."
        default: return "HTTP \(code)"
        }
    }

    // ── Graphe ──

    func graph(store: FondationStoreViewModel, extraPeers: [PeerLink] = []) -> (nodes: [MachineNode], edges: [MachineEdge]) {
        let me = store.shell?.environment
        let meId = me?.environmentId ?? "this"
        var nodes = [MachineNode(id: meId, name: me?.name ?? "This Mac", kind: .this, status: store.isConnected ? "In use" : "Offline", endpoint: store.baseURL.absoluteString)]
        var edges: [MachineEdge] = []
        let peers = store.peers + extraPeers
        for p in peers {
            nodes.append(MachineNode(id: p.environmentId, name: EnvPrefs.displayName(p.environmentId, fallback: p.name), kind: .peer,
                                     status: p.status == "connected" ? "In use" : p.status == "paired" ? "Standby" : "Offline", endpoint: p.endpoint))
            edges.append(MachineEdge(from: meId, to: p.environmentId, access: nil))
        }
        var known = Set(nodes.map(\.id))
        for p in peers {
            guard case .loaded(let links) = outgoing[p.environmentId] else { continue }
            for l in links {
                edges.append(MachineEdge(from: p.environmentId, to: l.environmentId, access: l.access))
                if !known.contains(l.environmentId) {
                    known.insert(l.environmentId)
                    nodes.append(MachineNode(id: l.environmentId, name: l.name, kind: .target, status: "Known only through a link", endpoint: l.endpoint))
                }
            }
        }
        return (nodes, edges)
    }
}

// MARK: - Carte

struct EnvironmentLinkMapView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Bindable var model: MachineLinksModel
    let find: String
    let zoom: CGFloat
    let onZoom: (CGFloat) -> Void
    var extraPeers: [PeerLink] = []

    @State private var selected: String?
    @State private var picked: Set<String> = []
    @State private var expanded = false
    @State private var linkSheet: LinkSheetRequest?
    @FocusState private var focused: Bool

    /// Au-delà, la colonne des machines liées se replie (T3 : « Show each machine on the map »).
    private static let foldAt = 8
    private static let shownWhenFolded = 6

    private var graph: (nodes: [MachineNode], edges: [MachineEdge]) { model.graph(store: store, extraPeers: extraPeers) }

    var body: some View {
        let g = graph
        let peers = g.nodes.filter { $0.kind == .peer }
        let folded = !expanded && peers.count > Self.foldAt
        let shownPeers = folded ? Array(peers.prefix(Self.shownWhenFolded)) : peers
        let hidden = folded ? Array(peers.dropFirst(Self.shownWhenFolded)) : []
        let targets = g.nodes.filter { $0.kind == .target }
        let q = find.lowercased()
        let visible = g.nodes.filter { q.isEmpty || $0.name.lowercased().contains(q) }
        VStack(spacing: 0) {
            if model.offline {
                Text("You appear to be offline.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
            }
            canvas(g: g, peers: shownPeers, hidden: hidden, targets: targets)
                .frame(height: max(179, CGFloat(max(shownPeers.count + (hidden.isEmpty ? 0 : 1), targets.count, 1)) * 64 + 50))
            if peers.count > Self.foldAt {
                HStack(spacing: 8) {
                    if folded {
                        SSmallButton("Show each machine on the map") { expanded = true }
                    } else {
                        SSmallButton("Show the first \(Self.shownWhenFolded) machines on the map") { expanded = false }
                        SSmallButton("Collapse these machines") { expanded = false }
                    }
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
            Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1)
            HStack(spacing: 8) {
                SText(text: "\(g.nodes.count) machine\(g.nodes.count == 1 ? "" : "s"), \(g.edges.count) link\(g.edges.count == 1 ? "" : "s")", size: 14, weight: .medium, lineHeight: 20)
                    .foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                if !picked.isEmpty {
                    SSmallButton("Link \(picked.count) machine\(picked.count == 1 ? "" : "s")…") {
                        linkSheet = LinkSheetRequest(source: nil, preset: picked)
                    }
                }
                SSmallButton("Link several…") { linkSheet = LinkSheetRequest(source: selectedPeer?.id, preset: []) }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1)
            details(g: g)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.downArrow) { moveSelection(visible, 1); return .handled }
        .onKeyPress(.rightArrow) { moveSelection(visible, 1); return .handled }
        .onKeyPress(.upArrow) { moveSelection(visible, -1); return .handled }
        .onKeyPress(.leftArrow) { moveSelection(visible, -1); return .handled }
        .onKeyPress(.space) {
            if let s = selected, s != g.nodes.first?.id { if picked.contains(s) { picked.remove(s) } else { picked.insert(s) } }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "+=-0")) { press in
            switch press.characters {
            case "+", "=": onZoom(min(2.5, zoom + 0.25))
            case "-": onZoom(max(0.5, zoom - 0.25))
            default: onZoom(1)
            }
            return .handled
        }
        .task(id: store.peers.map(\.environmentId)) {
            model.startNetworkWatch()
            await model.load(store: store)
        }
        .sheet(item: $linkSheet) { req in
            LinkSeveralSheet(store: store, model: model, graph: g, sourceId: req.source, preset: req.preset) {
                linkSheet = nil
                picked = []
                Task { await model.load(store: store) }
            }
        }
    }

    private var selectedPeer: MachineNode? {
        graph.nodes.first { $0.id == selected && $0.kind == .peer }
    }

    private func moveSelection(_ list: [MachineNode], _ d: Int) {
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == selected } ?? (d > 0 ? -1 : list.count)
        selected = list[(i + d + list.count) % list.count].id
    }

    // ── Dessin ──

    private func positions(peers: [MachineNode], hidden: [MachineNode], targets: [MachineNode], meId: String) -> [String: CGPoint] {
        var pos: [String: CGPoint] = [meId: CGPoint(x: 120, y: 60)]
        for (i, p) in peers.enumerated() { pos[p.id] = CGPoint(x: 400, y: 60 + CGFloat(i) * 64) }
        if !hidden.isEmpty { pos["cluster"] = CGPoint(x: 400, y: 60 + CGFloat(peers.count) * 64) }
        for (i, t) in targets.enumerated() { pos[t.id] = CGPoint(x: 680, y: 60 + CGFloat(i) * 64) }
        return pos
    }

    private func canvas(g: (nodes: [MachineNode], edges: [MachineEdge]), peers: [MachineNode], hidden: [MachineNode], targets: [MachineNode]) -> some View {
        let meId = g.nodes.first?.id ?? "this"
        let pos = positions(peers: peers, hidden: hidden, targets: targets, meId: meId)
        let hiddenIds = Set(hidden.map(\.id))
        let ids = Set(g.edges.map(\.id))
        return ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in
                for e in g.edges {
                    let from = pos[e.from] ?? (hiddenIds.contains(e.from) ? pos["cluster"] : nil)
                    let to = pos[e.to] ?? (hiddenIds.contains(e.to) ? pos["cluster"] : nil)
                    guard let a = from, let b = to else { continue }
                    let both = ids.contains(e.to + ">" + e.from)
                    // Deux liens opposés : deux courbes décalées, une par sens.
                    let bend: CGFloat = both ? (e.from < e.to ? 14 : -14) : 0
                    let start = CGPoint(x: a.x + (b.x >= a.x ? 85 : -85), y: a.y)
                    let end = CGPoint(x: b.x + (b.x >= a.x ? -85 : 85), y: b.y)
                    let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 + bend)
                    var path = Path()
                    path.move(to: start)
                    path.addQuadCurve(to: end, control: mid)
                    let isSelected = selected == e.from || selected == e.to
                    let color = isSelected ? SettingsColors.strong(scheme).opacity(0.8) : SettingsColors.muted(scheme).opacity(0.55)
                    ctx.stroke(path, with: .color(color), lineWidth: isSelected ? 1.75 : 1.25)
                    let ang = atan2(end.y - mid.y, end.x - mid.x)
                    var head = Path()
                    head.move(to: end)
                    head.addLine(to: CGPoint(x: end.x - 7 * cos(ang - 0.45), y: end.y - 7 * sin(ang - 0.45)))
                    head.addLine(to: CGPoint(x: end.x - 7 * cos(ang + 0.45), y: end.y - 7 * sin(ang + 0.45)))
                    head.closeSubpath()
                    ctx.fill(head, with: .color(color))
                }
            }
            ForEach(g.nodes.filter { pos[$0.id] != nil }) { n in
                node(n, g: g).position(pos[n.id]!)
            }
            if !hidden.isEmpty, let c = pos["cluster"] {
                clusterNode(hidden, source: g.nodes.first?.name ?? "This Mac").position(c)
            }
            if g.nodes.count == 1 {
                Text("Drag a plus onto a machine to link them.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    .position(x: 400, y: 60)
            }
        }
        .scaleEffect(zoom, anchor: .topLeading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture { selected = nil; focused = true }
    }

    private func node(_ n: MachineNode, g: (nodes: [MachineNode], edges: [MachineEdge])) -> some View {
        let isSel = selected == n.id
        let linksIn = g.edges.filter { $0.to == n.id }.count
        let subtitle: String = {
            if n.kind == .this {
                guard let r = model.relay else { return "Checking relay status…" }
                return r == "online" ? "This device · Relay online" : "This device"
            }
            if n.kind == .target { return n.status }
            if model.outgoing[n.id] == .notConnected { return "Not connected" }
            return "\(n.status) · \(linksIn) link\(linksIn == 1 ? "" : "s") in"
        }()
        return HStack(spacing: 8) {
            LucideIcon(name: n.kind == .this ? "laptop" : "server", size: 15).foregroundStyle(SettingsColors.strong(scheme).opacity(0.8))
            VStack(alignment: .leading, spacing: 0) {
                Text(n.name).font(SFont.ui(12, .semibold)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
                Text(subtitle).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1)
            }
            Spacer(minLength: 2)
            if picked.contains(n.id) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(T3.accent(scheme))
            }
            if n.kind != .target {
                Text("+").font(.system(size: 13, weight: .semibold)).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(SettingsColors.strong(scheme).opacity(0.06)))
                    .draggable(n.id)
                    .help("Link \(n.name) to another machine")
                    .accessibilityLabel("Link \(n.name) to another machine")
                    .accessibilityAction { linkSheet = LinkSheetRequest(source: n.kind == .peer ? n.id : nil, preset: []) }
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 170, height: 48)
        .background(RoundedRectangle(cornerRadius: 9).fill(scheme == .dark ? T3.hex(0x111111) : .white))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(isSel ? T3.accent(scheme) : SettingsColors.strong(scheme).opacity(0.18), lineWidth: isSel ? 1.5 : 1))
        .opacity(find.isEmpty || n.name.lowercased().contains(find.lowercased()) ? 1 : 0.35)
        .contentShape(Rectangle())
        .onTapGesture { selected = n.id; focused = true }
        .dropDestination(for: String.self) { items, _ in
            guard let from = items.first, from != n.id else { return false }
            linkSheet = LinkSheetRequest(source: from == g.nodes.first?.id ? nil : from, preset: [n.id])
            return true
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(n.name), \(subtitle)")
        .accessibilityAddTraits(isSel ? .isSelected : [])
    }

    private func clusterNode(_ hidden: [MachineNode], source: String) -> some View {
        let online = hidden.filter { $0.status == "In use" }.count
        let range = "\(hidden.first?.name ?? "")–\(hidden.last?.name ?? "")"
        return Button { expanded = true } label: {
            Text("+\(hidden.count)").font(SFont.ui(12, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                .frame(width: 170, height: 40)
                .background(RoundedRectangle(cornerRadius: 9).strokeBorder(SettingsColors.strong(scheme).opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(range), \(hidden.count) machines linked from \(source). \(online) in use.")
    }

    // ── Détails ──

    @ViewBuilder
    private func details(g: (nodes: [MachineNode], edges: [MachineEdge])) -> some View {
        if let id = selected, let n = g.nodes.first(where: { $0.id == id }) {
            MachineDetailsView(store: store, model: model, node: n, graph: g, onSelect: { selected = $0 },
                               onLinkFrom: { src, targets in linkSheet = LinkSheetRequest(source: src, preset: targets) })
        } else {
            Text("Select a machine to manage it.").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
    }
}

struct LinkSheetRequest: Identifiable {
    let id = UUID()
    /// Machine qui lie (`nil` : ce Mac).
    let source: String?
    let preset: Set<String>
}

// MARK: - Détails d'une machine

struct MachineDetailsView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Bindable var model: MachineLinksModel
    let node: MachineNode
    let graph: (nodes: [MachineNode], edges: [MachineEdge])
    let onSelect: (String) -> Void
    let onLinkFrom: (String?, Set<String>) -> Void
    @State private var filter = ""
    @State private var busy: String?
    @State private var error: String?

    private var meId: String { graph.nodes.first?.id ?? "" }
    private func name(_ id: String) -> String { graph.nodes.first { $0.id == id }?.name ?? id }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(node.name).font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Text(node.kind == .target ? "Known only through a link" : node.status).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                Spacer()
            }
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.removed) }
            switch node.kind {
            case .this:
                Text("Each line from here is a saved route to an environment.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                linkList(title: linksToTitle(out), edges: out, other: \.to)
                linkList(title: linkedFromTitle(incoming), edges: incoming, other: \.from)
            case .target:
                ForEach(incoming) { e in linkDetails(e) }
                Text("Not connected, so its links are not shown.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            case .peer:
                peerBody
            }
            addresses
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var out: [MachineEdge] { graph.edges.filter { $0.from == node.id } }
    private var incoming: [MachineEdge] { graph.edges.filter { $0.to == node.id } }

    private func linksToTitle(_ e: [MachineEdge]) -> String {
        e.isEmpty ? "Links to no one" : "Links to \(e.count) machine\(e.count == 1 ? "" : "s")"
    }
    private func linkedFromTitle(_ e: [MachineEdge]) -> String {
        e.isEmpty ? "No known machine links here" : "Linked from \(e.count) machine\(e.count == 1 ? "" : "s")"
    }

    @ViewBuilder private var peerBody: some View {
        let state = model.outgoing[node.id] ?? .loading
        let forward = graph.edges.first { $0.from == meId && $0.to == node.id }
        let back = graph.edges.first { $0.from == node.id && $0.to == meId }
        switch state {
        case .loading:
            Text("Loading links…").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        case .notConnected:
            Text("Not connected, so its links are not shown.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        case .failed(let why):
            Text("Could not load the links \(node.name) holds: \(why)").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        case .loaded:
            EmptyView()
        }
        if let forward, let back {
            Text("Two links, one each way.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            linkDetails(forward)
            linkDetails(back)
        } else if let forward {
            linkDetails(forward, linkBack: state == .notConnected ? nil : { onLinkFrom(node.id, [meId]) })
        }
        if case .loaded = state {
            linkList(title: linksToTitle(out), edges: out, other: \.to,
                     action: AnyView(SSmallButton("Link several…") { onLinkFrom(node.id, []) }))
        }
        linkList(title: linkedFromTitle(incoming), edges: incoming, other: \.from)
    }

    private func linkList(title: String, edges: [MachineEdge], other: KeyPath<MachineEdge, String>, action: AnyView? = nil) -> some View {
        let shown = edges.filter { filter.isEmpty || name($0[keyPath: other]).lowercased().contains(filter.lowercased()) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                if let action { action }
            }
            if edges.count > 5 {
                HStack {
                    STextField(placeholder: "Filter by name", text: $filter, width: 200).accessibilityLabel("Filter these machines by name")
                    Text("\(shown.count) of \(edges.count)").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                }
            }
            if edges.isEmpty {
                Text("No links").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            }
            ForEach(shown) { e in
                Button { onSelect(e[keyPath: other]) } label: {
                    HStack(spacing: 6) {
                        Text(name(e[keyPath: other])).font(SFont.ui(12)).foregroundStyle(SettingsColors.strong(scheme))
                        Text(MachineLinkAccess.label(e.access)).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func linkDetails(_ e: MachineEdge, linkBack: (() -> Void)? = nil) -> some View {
        HStack(spacing: 6) {
            Text(name(e.from)).font(SFont.ui(12, .medium))
            Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(SettingsColors.muted(scheme)).accessibilityLabel("links to")
            Text(name(e.to)).font(SFont.ui(12, .medium))
            Text("· \(MachineLinkAccess.label(e.access))").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            Spacer()
            if let linkBack { SSmallButton("Link back…") { linkBack() } }
            SSmallButton(busy == e.id ? "Forgetting…" : "Forget", destructive: true) { forget(e) }
                .disabled(busy != nil)
        }
        .foregroundStyle(SettingsColors.strong(scheme))
    }

    @ViewBuilder private var addresses: some View {
        if node.kind != .this {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Addresses").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                Text(node.endpoint).font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme)).textSelection(.enabled)
            }
        }
    }

    private func forget(_ e: MachineEdge) {
        busy = e.id
        error = nil
        Task {
            if e.from == meId {
                await store.deletePeer(e.to)
            } else if let why = await MachineLinksModel.unlink(base: store.baseURL, source: e.from, target: e.to) {
                error = why
            }
            busy = nil
            await model.load(store: store)
        }
    }
}

// MARK: - Link several

/// T3 LinkSeveralEnvironments : une machine (source) lie plusieurs machines d'un coup, avec un accès,
/// et peut demander à chacune de la lier en retour.
struct LinkSeveralSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Bindable var model: MachineLinksModel
    let graph: (nodes: [MachineNode], edges: [MachineEdge])
    let sourceId: String?
    let preset: Set<String>
    let onDone: () -> Void

    enum Outcome: Equatable { case linked(back: String?, backFailed: Bool), failed(String) }

    @State private var selected: Set<String> = []
    @State private var access = "auto"
    @State private var alsoBack = true
    @State private var busy = false
    @State private var linking: Set<String> = []
    @State private var outcomes: [String: Outcome] = [:]
    @State private var myAddress = ""

    private var meId: String { graph.nodes.first?.id ?? "" }
    private var source: MachineNode? { graph.nodes.first { $0.id == (sourceId ?? meId) } }
    private var sourceName: String { source?.name ?? "This Mac" }

    /// Machines que la source peut lier : ce Mac (si la source est une machine liée) et les machines que ce Mac lie.
    private var candidates: [MachineNode] {
        let all = graph.nodes.filter { $0.id != source?.id && $0.kind != .target }
        return preset.isEmpty ? all : all.filter { preset.contains($0.id) }
    }
    /// Machines connues seulement par un lien : sans adresse enregistrée ici, il faudrait un code d'appairage.
    private var unlisted: Int { preset.isEmpty ? graph.nodes.filter { $0.kind == .target }.count : 0 }
    private var alreadyLinked: Set<String> { Set(graph.edges.filter { $0.from == source?.id }.map(\.to)) }
    private var chosen: [MachineNode] { candidates.filter { selected.contains($0.id) && !isDone($0.id) } }
    private func isDone(_ id: String) -> Bool { if case .linked = outcomes[id] { return true }; return false }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(preset.count == 1 && candidates.count == 1 ? "Link \(sourceName) to \(candidates[0].name)" : "Link several machines from \(sourceName)")
                    .font(.system(size: 16, weight: .semibold))
                Text("Agents here can then launch, message and wait on threads on each machine you pick. Each appears under Authorized clients in that machine's Sharing & access, where it can be revoked.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
            }
            if candidates.isEmpty {
                Text(preset.isEmpty ? "This app knows no other machines. Add them under Environments first." : "This app is not connected to any of the machines you picked.")
                    .font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
            } else {
                machineList
            }
            if unlisted > 0 {
                Text(unlisted == 1 ? "1 machine needs a pairing code, so it is not listed." : "\(unlisted) machines need a pairing code, so they are not listed.")
                    .font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            }
            if !chosen.filter({ alreadyLinked.contains($0.id) }).isEmpty {
                Text("Already linked. Linking again renews it with the access you pick.").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            }
            if let via = viaNote { Text(via).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)) }
            summary
            accessPicker
            if sourceId != nil || candidates.contains(where: { $0.kind == .peer }) {
                Toggle(isOn: $alsoBack) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Also link each machine back to \(sourceName)").font(SFont.ui(13, .medium))
                        Text("Agents there can then work on \(sourceName) too.").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                    }
                }
                .toggleStyle(.checkbox).disabled(busy)
            }
            if needsMyAddress {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Address of this Mac").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                    STextField(placeholder: "http://host:port", text: $myAddress, width: 320, mono: true)
                }
            }
            HStack {
                Spacer()
                SButton(outcomes.isEmpty ? "Cancel" : "Done") { onDone() }.disabled(busy)
                if !(outcomes.count > 0 && !busy && chosen.isEmpty) {
                    SButton(busy ? "Linking…" : (chosen.count == 1 ? "Link 1 machine" : "Link \(chosen.count) machines"), prominent: true) { submit() }
                        .disabled(busy || chosen.isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            selected = preset.isEmpty ? [] : preset
            myAddress = Self.defaultAddress(store)
        }
    }

    /// Une machine liée qui lie ce Mac, ou un retour vers ce Mac, a besoin de son adresse.
    private var needsMyAddress: Bool {
        (sourceId != nil && selected.contains(meId)) || (sourceId == nil && alsoBack)
    }

    static func defaultAddress(_ store: FondationStoreViewModel) -> String {
        let port = store.baseURL.port ?? 7433
        if let ts = store.shell?.environment.tailscaleIp, !ts.isEmpty { return "http://\(ts):\(port)" }
        let host = ProcessInfo.processInfo.hostName
        return "http://\(host.hasSuffix(".local") ? host : host + ".local"):\(port)"
    }

    private var viaNote: String? {
        guard sourceId != nil, let target = chosen.first(where: { $0.kind == .peer }),
              store.peers.contains(where: { $0.environmentId == target.id }) else { return nil }
        let mine = graph.edges.first { $0.from == meId && $0.to == target.id }
        guard (mine?.access ?? "full-access") == "full-access" else { return nil }
        return "\(graph.nodes.first?.name ?? "This Mac") links to \(target.name) at full access, so it gets the pairing code. No code to paste."
    }

    private var machineList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Computers").font(SFont.ui(12, .medium))
                Spacer()
                let selectable = candidates.filter { !isDone($0.id) }
                SSmallButton(chosen.count == selectable.count && !selectable.isEmpty ? "Select none" : "Select all") {
                    selected = chosen.count == selectable.count ? [] : Set(selectable.map(\.id))
                }
                .disabled(busy || selectable.isEmpty)
            }
            VStack(spacing: 0) {
                ForEach(candidates) { m in
                    HStack(spacing: 8) {
                        Toggle("", isOn: Binding(get: { selected.contains(m.id) && !isDone(m.id) }, set: { on in
                            if on { selected.insert(m.id) } else { selected.remove(m.id) }
                        }))
                        .toggleStyle(.checkbox).labelsHidden().disabled(busy || isDone(m.id))
                        LucideIcon(name: m.kind == .this ? "laptop" : "server", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(m.name).font(SFont.ui(13, .medium)).lineLimit(1)
                            if case .failed(let why) = outcomes[m.id] { Text(why).font(SFont.ui(11)).foregroundStyle(T3.removed) }
                            if case .linked(let back?, true) = outcomes[m.id] { Text("Could not link back: \(back)").font(SFont.ui(11)).foregroundStyle(T3.removed) }
                        }
                        Spacer()
                        if let st = status(m.id) { Text(st).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)) }
                    }
                    .padding(.horizontal, 10).frame(minHeight: 34)
                }
            }
            .background(RoundedRectangle(cornerRadius: 8).strokeBorder(SettingsColors.cardBorder(scheme), lineWidth: 1))
        }
    }

    private func status(_ id: String) -> String? {
        if linking.contains(id) { return "Linking…" }
        switch outcomes[id] {
        case .linked(_, let backFailed)?:
            if !alsoBack { return "Linked" }
            return backFailed ? "Linked one way" : "Linked both ways"
        case .failed?: return "Failed"
        case nil: return alreadyLinked.contains(id) ? "Linked" : nil
        }
    }

    @ViewBuilder private var summary: some View {
        if !outcomes.isEmpty && !busy {
            let linked = outcomes.values.filter { if case .linked = $0 { return true }; return false }.count
            let failed = outcomes.count - linked
            let backFailed = outcomes.values.filter { if case .linked(_, true) = $0 { return true }; return false }.count
            let head = failed == 0 ? (linked == 1 ? "Linked 1 machine." : "Linked \(linked) machines.")
                : "Linked \(linked) of \(outcomes.count). The ones that failed stay selected, so you can try them again."
            let tail = backFailed == 0 ? "" : (backFailed == 1 ? " 1 machine could not link back." : " \(backFailed) machines could not link back.")
            Text(head + tail).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        }
    }

    private var accessPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Access").font(SFont.ui(12, .medium))
            Picker("Access", selection: $access) {
                ForEach(MachineLinkAccess.levels, id: \.value) { l in Text(l.label).tag(l.value) }
            }
            .labelsHidden().pickerStyle(.menu).frame(width: 200).disabled(busy)
            Text(MachineLinkAccess.levels.first { $0.value == access }?.detail ?? "").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            Text("An agent never gets more access there than its own mode here. Below full access, it can change only threads this link started, not that machine's own threads, projects or settings.")
                .font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func submit() {
        let targets = chosen
        let base = store.baseURL
        let src = sourceId
        let me = meId
        let address = myAddress.trimmingCharacters(in: .whitespaces)
        let meName = graph.nodes.first?.name ?? "Mac"
        let lvl = access
        let back = alsoBack
        let peers = store.peers
        busy = true
        linking = Set(targets.map(\.id))
        Task {
            for t in targets {
                var failure: String?
                if let src {
                    // Une machine liée lie ce Mac (son adresse) ou une autre machine que ce Mac lie.
                    failure = await MachineLinksModel.link(base: base, source: src, target: t.id == me ? nil : t.id, endpoint: address, access: lvl, name: meName)
                } else if let p = peers.first(where: { $0.environmentId == t.id }) {
                    failure = await MachineLinksModel.renew(base: base, peer: p, access: lvl)
                } else {
                    failure = "This app is not connected to any of the machines you picked."
                }
                if let failure {
                    outcomes[t.id] = .failed(failure)
                } else if back {
                    // Retour : t lie la source.
                    var backWhy: String?
                    if t.id == me, let src, let p = peers.first(where: { $0.environmentId == src }) {
                        backWhy = await MachineLinksModel.renew(base: base, peer: p, access: lvl)
                    } else if t.id != me {
                        backWhy = await MachineLinksModel.link(base: base, source: t.id, target: src, endpoint: address, access: lvl, name: meName)
                    }
                    outcomes[t.id] = .linked(back: backWhy, backFailed: backWhy != nil)
                    if backWhy != nil {
                        ToastCenter.shared.show(.error, "Could not link \(t.name) back to \(sourceName)", description: backWhy)
                    }
                } else {
                    outcomes[t.id] = .linked(back: nil, backFailed: false)
                }
                linking.remove(t.id)
            }
            selected = Set(outcomes.compactMap { if case .failed = $0.value { return $0.key }; return nil })
            busy = false
            await store.refreshAdminData()
            await model.load(store: store)
        }
    }
}
