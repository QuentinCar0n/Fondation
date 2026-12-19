import AppKit
import FondationKit
import SwiftUI
import UniformTypeIdentifiers

/// Ordre manuel des projets (T3 `projectOrder` + `reorderProjects`) : avec General > Project order = Manual,
/// les dossiers de projet de la sidebar se déplacent par glisser-déposer. L'ordre est gardé sur l'appareil
/// (T3 le garde dans l'état d'interface local, `t3code:ui-state:v1`) et sert aussi au menu de portée et à la palette.
enum ManualProjectOrder {
    static let key = "pref.projectOrderManual"
    static let dragPrefix = "fondation-project:"

    static func ids(_ csv: String) -> [String] { csv.split(separator: ",").map(String.init).filter { !$0.isEmpty } }

    /// Projets rangés selon l'ordre enregistré ; les projets absents de la liste gardent l'ordre du serveur, à la fin.
    static func apply(_ projects: [Project], csv: String) -> [Project] {
        let order = ids(csv)
        guard !order.isEmpty else { return projects }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return projects.enumerated().sorted { a, b in
            let ra = rank[a.element.id] ?? (order.count + a.offset)
            let rb = rank[b.element.id] ?? (order.count + b.offset)
            return ra < rb
        }.map(\.element)
    }

    /// Comme `wae` de T3 : retire le projet déplacé et l'insère à la place de la cible.
    static func move(_ dragged: String, onto target: String, visible: [String], csv: String) -> String {
        guard dragged != target else { return csv }
        var list = visible
        guard let from = list.firstIndex(of: dragged), let to = list.firstIndex(of: target) else { return csv }
        list.remove(at: from)
        list.insert(dragged, at: to)
        return list.joined(separator: ",")
    }
}

/// En-tête de dossier de projet déplaçable (ordre Manual seulement) : trait d'insertion pendant le survol.
struct ProjectReorderModifier: ViewModifier {
    let projectId: String
    let visible: [String]
    let enabled: Bool
    @AppStorage(ManualProjectOrder.key) private var csv = ""
    @State private var targeted = false

    func body(content: Content) -> some View {
        if enabled {
            content
                .onDrag { NSItemProvider(object: (ManualProjectOrder.dragPrefix + projectId) as NSString) }
                .onDrop(of: [.text], isTargeted: $targeted) { providers in
                    guard let p = providers.first else { return false }
                    _ = p.loadObject(ofClass: NSString.self) { obj, _ in
                        guard let s = obj as? String, s.hasPrefix(ManualProjectOrder.dragPrefix) else { return }
                        let dragged = String(s.dropFirst(ManualProjectOrder.dragPrefix.count))
                        DispatchQueue.main.async {
                            csv = ManualProjectOrder.move(dragged, onto: projectId, visible: visible, csv: csv)
                        }
                    }
                    return true
                }
                .overlay(alignment: .top) {
                    if targeted { Rectangle().fill(Color.accentColor).frame(height: 2).padding(.horizontal, 12) }
                }
                .accessibilityHint("Drag to reorder projects")
        } else {
            content
        }
    }
}
