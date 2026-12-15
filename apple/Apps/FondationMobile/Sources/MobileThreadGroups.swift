import SwiftUI
import FondationKit

// Groupes de fils de la liste iOS, T3 apps/mobile/src/features/threads/thread-list-v2-items.tsx :
// - ThreadListV2GroupHeader : chevron, nom, nombre de fils ; appui = replier / déplier
//   (indices "Hides the group's threads." / "Shows the group's threads.") ; appui long ou "⋯"
//   (a11y "Group actions for <nom>") : "Rename group", "Ungroup threads" (destructif) ;
// - ThreadGroupRail : trait vertical à gauche des lignes du groupe ;
// - menu du fil (iOS, fil groupé) : sous-menu "Group" (autres groupes, "New group…", "Remove from group") ;
//   fil sans groupe : "Add to group" (ou "Add to group…" quand aucun groupe n'existe).
// Fondation : groupe = `group_name` du fil (update_thread ; "" retire du groupe). "subagents" est réservé.

enum MobileThreadGroups {
    enum Entry: Identifiable {
        case row(MobileListRowData)
        case group(name: String, rows: [MobileListRowData])
        var id: String {
            switch self {
            case .row(let r): r.id
            case .group(let name, _): "group:\(name)"
            }
        }
    }

    static func name(_ t: ThreadSummary) -> String? {
        guard let g = t.groupName?.trimmingCharacters(in: .whitespaces), !g.isEmpty, g != "subagents" else { return nil }
        return g
    }

    /// Lignes actives dans l'ordre du shell ; un groupe prend la place de son fil le plus haut.
    static func entries(_ rows: [MobileListRowData]) -> [Entry] {
        var out: [Entry] = []
        var index: [String: Int] = [:]
        for r in rows {
            guard let g = name(r.thread) else { out.append(.row(r)); continue }
            if let i = index[g], case .group(_, let members) = out[i] {
                out[i] = .group(name: g, rows: members + [r])
            } else {
                index[g] = out.count
                out.append(.group(name: g, rows: [r]))
            }
        }
        return out
    }

    static func names(_ shell: ShellSnapshot?) -> [String] {
        Array(Set((shell?.activeThreads ?? []).compactMap(name))).sorted()
    }

    @MainActor
    static func setGroup(_ store: FondationStoreViewModel, ids: [String], name: String) async {
        // [w4] T3 threadGroupActions : échecs comptés, alerte « Could not update group » ou « N threads could not be updated ».
        var failures: [String] = []
        for id in ids {
            let body: [String: Any] = [
                "idempotency_key": "k_\(UUID().uuidString)",
                "command": [
                    "type": "update_thread", "thread_id": id, "title": NSNull(), "provider_instance_id": NSNull(),
                    "model_id": NSNull(), "runtime_mode": NSNull(), "interaction_mode": NSNull(), "pinned": NSNull(),
                    "group_name": name,
                ] as [String: Any],
            ]
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/dispatch"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    failures.append(String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyB ?? "HTTP \(http.statusCode)")
                }
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        await store.refreshShell()
        if let first = failures.first {
            let n = failures.count
            let title = n == ids.count ? "Could not update group" : "\(n == 1 ? "1 thread could not be updated" : "\(n) threads could not be updated")"
            MobileThreadPRLinks.alert(title, first)
        }
    }
}

/// Groupes repliés (persistés sur l'appareil, comme l'état replié des groupes T3).
@MainActor @Observable
final class MobileThreadGroupFolds {
    static let shared = MobileThreadGroupFolds()
    private(set) var collapsed: Set<String>
    private init() {
        collapsed = Set(UserDefaults.standard.stringArray(forKey: "fondation.mobile.groups.collapsed") ?? [])
    }
    func toggle(_ name: String) {
        if collapsed.contains(name) { collapsed.remove(name) } else { collapsed.insert(name) }
        UserDefaults.standard.set(Array(collapsed), forKey: "fondation.mobile.groups.collapsed")
    }
}

/// T3 `ThreadListV2GroupHeader`.
struct MobileThreadGroupHeader: View {
    let name: String
    let count: Int
    /// [w4] Pull requests liées aux fils du groupe (T3 heading.pullRequestCount).
    var pullRequestCount = 0
    let collapsed: Bool
    let active: Bool
    let onToggle: () -> Void
    let onRename: () -> Void
    let onUngroup: () -> Void

    private var label: String {
        let base = "\(name), \(count) \(count == 1 ? "thread" : "threads")"
        return pullRequestCount > 0 ? "\(base), \("Pull requests: \(pullRequestCount)")" : base
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3M.muted)
                        .rotationEffect(.degrees(collapsed ? -90 : 0))
                        .frame(width: 20, alignment: .leading)
                    Text(name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(active ? T3M.fg : T3M.fg.opacity(0.45))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(T3M.muted)
                        .frame(minWidth: 12)
                }
                .padding(.trailing, 4)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityHint(collapsed ? "Shows the group's threads." : "Hides the group's threads.")
            .accessibilityValue(collapsed ? "collapsed" : "expanded")
            .contextMenu { menu }
            Menu { menu } label: {
                Image(systemName: "ellipsis").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Group actions for \(name)")
        }
        .padding(.leading, 20).padding(.trailing, 4).padding(.top, 4)
    }

    @ViewBuilder private var menu: some View {
        Button(action: onRename) { Label("Rename group", systemImage: "pencil") }
        Button(role: .destructive, action: onUngroup) { Label("Ungroup threads", systemImage: "list.bullet.indent") }
    }
}

/// T3 `ThreadGroupRail` : trait sous le chevron qui rejoint le milieu de chaque ligne par un coude arrondi.
struct MobileThreadGroupRail: View {
    let last: Bool
    var body: some View {
        GeometryReader { g in
            Path { p in
                let x: CGFloat = 0.5, mid = g.size.height / 2, r: CGFloat = 4
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: mid - r))
                p.addQuadCurve(to: CGPoint(x: x + r, y: mid), control: CGPoint(x: x, y: mid))
                p.addLine(to: CGPoint(x: 8, y: mid))
                if !last {
                    p.move(to: CGPoint(x: x, y: mid - r))
                    p.addLine(to: CGPoint(x: x, y: g.size.height))
                }
            }
            .stroke(T3M.fg.opacity(0.2), lineWidth: 1)
        }
        .frame(width: 8)
        .padding(.leading, 26)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Entrées du menu d'un fil (T3 groupMenuItems, variante iOS).
struct MobileThreadGroupMenuItems: View {
    let thread: ThreadSummary
    let groups: [String]
    let onJoin: (String) -> Void
    let onNew: () -> Void
    let onRemove: () -> Void

    var body: some View {
        let current = MobileThreadGroups.name(thread)
        let joinable = groups.filter { $0 != current }
        if current != nil {
            Menu {
                ForEach(joinable, id: \.self) { g in Button(g) { onJoin(g) } }
                Button(action: onNew) { Label("New group…", systemImage: "plus") }
                Button(action: onRemove) { Label("Remove from group", systemImage: "minus") }
            } label: { Label("Group", systemImage: "list.bullet.indent") }
        } else if joinable.isEmpty {
            Button(action: onNew) { Label("Add to group…", systemImage: "list.bullet.indent") }
        } else {
            Menu {
                ForEach(joinable, id: \.self) { g in Button(g) { onJoin(g) } }
                Button(action: onNew) { Label("New group…", systemImage: "plus") }
            } label: { Label("Add to group", systemImage: "list.bullet.indent") }
        }
    }
}
