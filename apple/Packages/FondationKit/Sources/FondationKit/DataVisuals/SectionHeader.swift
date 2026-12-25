import SwiftUI

/// The title above a group of cards ("Highlights", "Trends"), an optional one-line subtitle, and
/// an optional trailing action ("Show All"). Marked as a header for VoiceOver.
public struct SectionHeader: View {
    let title: String
    let subtitle: String?
    let actionTitle: String?
    let action: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    public init(_ title: String, subtitle: String? = nil, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .textFont(DataType.section)
                    .foregroundStyle(DataSurface.primary(scheme))
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                }
            }
            Spacer(minLength: 8)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.plain)
                    .textFont(.style(.subheadline, weight: .semibold))
                    .foregroundStyle(DataHue.accent.ink(scheme))
                    .frame(minHeight: DataMetrics.minTarget)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 4)
    }
}

#Preview("SectionHeader") {
    VStack(spacing: 16) {
        SectionHeader("Highlights")
        SectionHeader("Trends", subtitle: "Last 30 days", actionTitle: "Show All") {}
    }
    .padding()
}
