import SwiftUI

/// Interrupteur de ligne des feuilles du fil (Thread settings : Thinking, Ultracode, Fast Mode).
/// T3 SwitchRow (ThreadSettingsSheet.tsx) bascule au toucher de toute la ligne ; le Toggle SwiftUI d'une
/// List ne bascule qu'au toucher de l'interrupteur, et un appui au centre de la ligne (VoiceOver, robot)
/// ne faisait rien. Ici la ligne entière bascule et l'élément d'accessibilité reste un interrupteur.
struct MobileRowToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 8)
            // Teinte d'accent unique (Thinking, Ultracode, Fast Mode identiques), comme la pastille Reasoning.
            Toggle("", isOn: configuration.$isOn).labelsHidden().tint(T3M.primary).allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

extension ToggleStyle where Self == MobileRowToggleStyle {
    static var mobileRow: MobileRowToggleStyle { MobileRowToggleStyle() }
}
