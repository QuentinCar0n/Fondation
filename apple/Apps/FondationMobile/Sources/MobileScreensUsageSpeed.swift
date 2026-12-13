import SwiftUI
import FondationKit

// [ios-screens] Barre "By speed" de la section Cost (T3 UsageRouteScreen.tsx:818-864, ShareBar) :
// Standard / Fast / Ultrafast, à droite du titre "<$> premium". Données démon : fast_cost_usd,
// ultrafast_cost_usd, speed_premium_usd (fondation-store usage.rs, journaux avec usage.speed).
struct MobileScreensSpeedBar: View {
    let standard: Double
    let fast: Double
    let ultrafast: Double
    let premium: Double
    let usd: (Double) -> String

    var body: some View {
        let segments = [("Standard", standard, 0.35), ("Fast", fast, 0.7), ("Ultrafast", ultrafast, 1.0)].filter { $0.1 > 0 }
        let total = max(segments.reduce(0) { $0 + $1.1 }, 0.000_001)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("By speed").font(.system(size: 14)).foregroundStyle(T3M.muted)
                Spacer()
                Text("\(usd(premium)) premium").font(.system(size: 13)).monospacedDigit().foregroundStyle(T3M.muted)
            }
            .accessibilityElement(children: .combine)
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(segments, id: \.0) { s in
                        Rectangle().fill(T3M.primary.opacity(s.2)).frame(width: max(0, geo.size.width * s.1 / total - 2))
                    }
                }
            }
            .frame(height: 8)
            .clipShape(Capsule())
            ForEach(segments, id: \.0) { s in
                HStack {
                    Circle().fill(T3M.primary.opacity(s.2)).frame(width: 8, height: 8)
                    Text(s.0).font(.system(size: 14)).foregroundStyle(T3M.muted)
                    Spacer()
                    Text(usd(s.1)).font(.system(size: 14)).monospacedDigit().foregroundStyle(T3M.fg)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
