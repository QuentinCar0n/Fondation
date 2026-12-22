import FondationKit
import SwiftUI

// Title of a settings row (`SRow`, `SStackRow`): its text, the rule for the text under it, its reset icon.

enum SRowText {
    /// Text under a row's title: the explanation joins it only where no info button would show it.
    static func detail(_ detail: String, info: String, hosted: Bool) -> String {
        hosted ? detail : [detail, info].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Titre de ligne (14 pt, normal), surligné quand il contient la recherche.
struct SRowTitle: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var query: String = ""
    var body: some View {
        Group {
            if query.isEmpty || text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
                SText(text: text, size: 14, weight: .regular, lineHeight: 20)
            } else {
                SHighlightedText(text: text, query: query).font(SFont.ui(14)).frame(minHeight: 20)
            }
        }
        .foregroundStyle(SettingsColors.strong(scheme))
    }
}

/// Icône ↺ (`SettingResetButton`) à côté d'un titre de ligne, visible seulement quand la valeur
/// diffère du défaut ; un clic remet le défaut.
struct SResetIcon: View {
    @Environment(\.colorScheme) private var scheme
    let changed: Bool
    let label: String
    let action: () -> Void
    init(_ changed: Bool, label: String, action: @escaping () -> Void) {
        self.changed = changed
        self.label = label
        self.action = action
    }
    var body: some View {
        if changed {
            Button(action: action) {
                LucideIcon(name: "rotate-ccw", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(label)
            .accessibilityLabel(label)
        }
    }
}
