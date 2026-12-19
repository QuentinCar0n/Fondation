import Foundation

/// Commandes T3 sans raccourci par défaut mais liables (Settings › Keybindings › Add keybinding) :
/// "Composer: Cycle Host", "Composer: Increase Effort", "Composer: Decrease Effort", et une commande
/// "Run Script: <nom>" par script de projet (`script.<id>.run`).
enum KeybindingExtras {
    static let unbound: [(command: String, title: String, when: String)] = [
        ("composer.cycleHost", "Composer: Cycle Host", "!terminalFocus"),
        ("composer.increaseEffort", "Composer: Increase Effort", "!terminalFocus"),
        ("composer.decreaseEffort", "Composer: Decrease Effort", "!terminalFocus"),
    ]

    /// Scripts de tous les projets (clés `fondation.projectScripts.<projet>`).
    static func allScripts(defaults: UserDefaults = .standard) -> [ProjectScript] {
        let prefix = "fondation.projectScripts."
        return defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }.sorted().flatMap { key -> [ProjectScript] in
            guard let data = defaults.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([ProjectScript].self, from: data)) ?? []
        }
    }

    /// Libellé T3 : "Run Script: <nom>" pour `script.<id>.run`, sinon le titre d'une commande non liée.
    static func title(for command: String) -> String? {
        if command.hasPrefix("script."), command.hasSuffix(".run") {
            let id = command.dropFirst("script.".count).dropLast(".run".count)
            let name = allScripts().first { $0.id.uuidString == id }?.name ?? String(id)
            return "Run Script: \(name)"
        }
        return unbound.first { $0.command == command }?.title
    }
}
