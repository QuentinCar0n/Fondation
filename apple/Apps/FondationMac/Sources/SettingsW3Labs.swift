import FondationKit
import SwiftUI

// Labs (T3 LabsSettingsPanel) : « Two-line folder rows » sous « Boring sidebar ».

enum LabsW3 {
    /// Préférence d'appareil (T3 `boringSidebarMultilineRows`, devicePreference).
    static let boringMultilineKey = "pref.labs.boringSidebarMultilineRows"
}

extension SidebarRowLayout {
    /// Ligne d'un dossier sur deux lignes : le titre, puis les éléments placés sur la carte dans
    /// Appearance (sans le projet, déjà nommé par le dossier).
    var folderTwoLines: SidebarRowLayout {
        let all = top + middle + bottom
        let title = all.filter { Self.id($0) == "title" }
        let rest = all.filter { !["title", "projectIcon", "projectName"].contains(Self.id($0)) }
        return SidebarRowLayout(top: title.isEmpty ? ["title"] : title, middle: rest, bottom: [], hidden: hidden, keep: [])
    }
}

/// Ligne Labs visible quand « Boring sidebar » est activé.
struct BoringSidebarMultilineRow: View {
    @AppStorage(LabsW3.boringMultilineKey) private var on = false
    var body: some View {
        SRow("Two-line folder rows", "Show folder threads on two lines: the title, then the items you place on the sidebar thread card in Appearance.") {
            SSwitch(isOn: $on, label: "Two-line folder rows")
        }
    }
}

/// Fragments de texte des réglages (touche de commande affichée dans les descriptions).
enum SettingsCopy {
    static let cmd = "⌘"
}
