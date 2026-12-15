import SwiftUI

// [ios-screens] T3 iOS components/ui/ListToggleRow.tsx : interrupteur de réglage sur plusieurs environnements.
// Valeur commune : interrupteur normal. Valeurs différentes (nil) : bouton "Mixed · Set on" (libellé
// d'accessibilité "Set <réglage> on for selected environments"), puis "Mixed · Set off" ("Set <réglage> off
// for selected environments") une fois choisi : il inverse le dernier choix tant que des environnements
// gardent une autre valeur. Indice d'accessibilité = description.

struct MobileScreensListToggleRow: View {
    var icon: String? = nil
    let label: String
    var subtitle: String? = nil
    var hint: String? = nil
    let value: Bool?
    var separated = false
    var disabled = false
    let onChange: (Bool) -> Void
    @State private var picked = false

    var body: some View {
        if let value {
            MSSwitch(icon: icon, label: label, subtitle: subtitle, hint: hint,
                     isOn: Binding(get: { value }, set: { picked = $0; onChange($0) }), separated: separated, disabled: disabled)
        } else {
            VStack(spacing: 0) {
                if separated { MSSeparator.row(icon: icon) }
                MSRowLayout(icon: icon, label: label, description: subtitle, disabled: disabled) {
                    Button { picked.toggle(); onChange(picked) } label: {
                        Text(picked ? "Mixed · Set off" : "Mixed · Set on")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(T3M.fg.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .accessibilityLabel(picked ? "Set \(label) off for selected environments" : "Set \(label) on for selected environments")
                    .accessibilityHint(hint ?? "")
                }
            }
        }
    }
}
