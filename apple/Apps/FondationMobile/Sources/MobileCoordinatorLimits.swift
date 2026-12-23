import FondationKit
import SwiftUI

// Settings > Agents, Coordinator Mode (#12): sub-agents of one chat that run at once, and turns
// one provider account runs at once. The daemon keeps both (4 and 6 by default).
struct MobileCoordinatorLimitsSection: View {
    let store: FondationStoreViewModel

    var body: some View {
        MSSection("Coordinator Mode", info: "Past these limits, sub-agents wait to start and turns wait for a slot.") {
            row("Sub-agents per chat", \.coordinatorMaxChildren, CoordinatorMode.defaultMaxChildren)
            MSSeparator(icon: false)
            row("Turns per account", \.maxTurnsPerAccount, CoordinatorMode.defaultMaxTurnsPerAccount)
        }
    }

    private func row(_ label: String, _ kp: WritableKeyPath<ServerSettings, Int?>, _ fallback: Int) -> some View {
        let value = store.settings?[keyPath: kp] ?? fallback
        return HStack {
            Text(label).textFont(MSType.body)
            Spacer()
            Stepper(value: Binding(get: { value }, set: { v in
                guard var s = store.settings else { return }
                s[keyPath: kp] = v
                Task { await store.saveSettings(s) }
            }), in: CoordinatorMode.limitRange) {
                Text("\(value)").textFont(MSType.body).monospacedDigit()
            }
            .fixedSize()
            .accessibilityLabel(label)
            .accessibilityValue("\(value)")
            .disabled(store.settings == nil)
        }
        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
        .frame(minHeight: MSMetrics.hig.minRow)
    }
}
