import SwiftUI

/// The `<health_summary>` of a user message, drawn under the bubble like an attachment: a heart,
/// "Health summary · Steps · 30 days" and a chevron. A tap opens the summary's lines in a small
/// card (metric, unit, then its facts). The open state lives in `TimelineExpandedMessages` so the
/// iOS timeline, which rebuilds its cells, keeps it.
struct HealthSummaryChip: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineMobileActions) private var mobile
    let summary: HealthSummaryAttachment
    /// Key of the open state (the message id).
    let id: String

    private var key: String { "health_summary:\(id)" }
    private var open: Bool { TimelineExpandedMessages.shared.ids.contains(key) }
    private var fill: Color { scheme == .dark ? Color(white: mobile ? 0.15 : 0.118) : Color(white: mobile ? 0.93 : 0.94) }
    private static let heart = Color(red: 1.0, green: 0.22, blue: 0.37)

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Button {
                let expanded = TimelineExpandedMessages.shared
                withAnimation(.easeInOut(duration: 0.15)) {
                    if expanded.ids.contains(key) { expanded.ids.remove(key) } else { expanded.ids.insert(key) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "heart.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(Self.heart)
                    Text(summary.title).font(.system(size: 12)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9).frame(height: mobile ? 28 : 24)
                .background(fill, in: RoundedRectangle(cornerRadius: mobile ? 14 : 7, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(summary.title)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint(open ? "Hides the shared health data" : "Shows the health data shared with this message")
            if open { details.transition(.opacity) }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(summary.notes.enumerated()), id: \.offset) { _, note in
                Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(summary.metrics.enumerated()), id: \.offset) { _, m in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(m.name).font(.system(size: 13, weight: .semibold))
                        if let unit = m.unit { Text(unit).font(.system(size: 11)).foregroundStyle(.secondary) }
                    }
                    ForEach(Array(m.facts.enumerated()), id: \.offset) { _, fact in
                        Text(Self.capitalized(fact)).font(.system(size: 12))
                            .foregroundStyle(scheme == .dark ? Color(white: 0.85) : Color(white: 0.2))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !summary.complete {
                Text("This summary was cut off.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: 420, alignment: .leading)
        .background(fill, in: RoundedRectangle(cornerRadius: mobile ? 16 : 12, style: .continuous))
    }

    static func capitalized(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
}
