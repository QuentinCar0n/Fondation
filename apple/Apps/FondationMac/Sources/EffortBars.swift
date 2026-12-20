import SwiftUI
import FondationKit

/// Settings > Appearance > Effort display "Bars": the model chip shows the reasoning effort as
/// five rising bars, as many filled as the level (Low 1 ... Max 5), instead of its name.
struct ModelEffortBars: View {
    @Environment(\.colorScheme) private var scheme
    let effort: ReasoningEffort

    static func filled(_ effort: ReasoningEffort) -> Int {
        (ReasoningEffort.allCases.firstIndex(of: effort) ?? 0) + 1
    }

    var body: some View {
        let on = Self.filled(effort)
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<ReasoningEffort.allCases.count, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(FStyle.fgMuted(scheme).opacity(i < on ? 0.9 : 0.25))
                    .frame(width: 2.5, height: 4 + CGFloat(i) * 2)
            }
        }
        .frame(height: 12, alignment: .bottom)
        .accessibilityHidden(true)
    }
}
