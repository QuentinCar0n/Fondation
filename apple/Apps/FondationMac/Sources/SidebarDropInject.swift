import AppKit
import Foundation

/// Test des dépôts de la sidebar sans session de glisser AppKit (les glisser CGEvent n'en ouvrent
/// aucune sur cette machine). `FONDATION_SIDEBAR_DROP="cible=charge;cible=charge"` :
/// - cible : `pinned`, `active`, `settled`, `group:<nom>`, `row:<threadId>` ou `folders`
/// - charge : un id de thread, ou des chemins absolus séparés par des virgules.
/// Chaque charge passe par un presse-papiers nommé, en ressort en `NSItemProvider` (comme un vrai
/// dépôt), puis le hook appelle le même gestionnaire que le `.onDrop` de la cible.
enum SidebarDropInject {
    struct Step { let target: String; let providers: [NSItemProvider] }

    static var steps: [Step] {
        guard let raw = ProcessInfo.processInfo.environment["FONDATION_SIDEBAR_DROP"], !raw.isEmpty else { return [] }
        return raw.split(separator: ";").compactMap { piece in
            let parts = piece.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            return Step(target: parts[0], providers: providers(parts[1]))
        }
    }

    static var delay: Duration {
        .milliseconds(Int(ProcessInfo.processInfo.environment["FONDATION_SIDEBAR_DROP_DELAY_MS"] ?? "") ?? 2500)
    }

    private static func providers(_ payload: String) -> [NSItemProvider] {
        let pb = NSPasteboard(name: NSPasteboard.Name("fondation.sidebar.drop.test"))
        pb.clearContents()
        let objects: [NSPasteboardWriting] = payload.split(separator: ",").map { piece in
            let v = String(piece)
            return v.hasPrefix("/") ? URL(fileURLWithPath: v) as NSURL : v as NSString
        }
        pb.writeObjects(objects)
        return (pb.pasteboardItems ?? []).compactMap { item in
            if let s = item.string(forType: .fileURL), let url = URL(string: s) { return NSItemProvider(object: url as NSURL) }
            if let s = item.string(forType: .string) { return NSItemProvider(object: s as NSString) }
            return nil
        }
    }
}
