import SwiftUI

// Home tab of the Health page: the sync explainer (empty state), suggestion cards that start a
// chat, and the metric tiles with their 30-day charts.

// MARK: - Sync explainer

/// iPhone, then the Mac: the two steps that bring Apple Health data here, as two plain rows.
/// Used by "How sync works" on the opt-in screen.
struct HealthSyncFlow: View {
    let platform: HealthPlatform
    @Environment(\.colorScheme) private var scheme

    private var steps: [(symbol: String, title: String, text: String)] {
        platform == .mac
            ? [("iphone", "On your iPhone", "Open Fondation, go to Health and connect Apple Health. Then tap Sync now."),
               ("macbook", "On this Mac", "Daily summaries arrive here over Fondation Connect, with charts and trends.")]
            : [("iphone", "On this iPhone", "Connect Apple Health. Only daily totals and averages are computed here."),
               ("macbook", "On your Mac", "Summaries go to your own Mac over Fondation Connect. Nothing goes to any cloud.")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(steps, id: \.title) { s in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: s.symbol)
                        .textFont(.style(.subheadline))
                        .foregroundStyle(DataSurface.secondary(scheme))
                        .glyphColumn(24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).textFont(.style(.subheadline, weight: .semibold)).foregroundStyle(DataSurface.primary(scheme))
                        Text(s.text).textFont(.style(.footnote)).foregroundStyle(DataSurface.secondary(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Home before the first sync: the empty state in a card, the two steps, and Sync now on the phone.
struct HealthEmptyData: View {
    let platform: HealthPlatform
    let model: HealthModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        DataCard {
            VStack(spacing: 8) {
                DataEmptyState(symbol: "heart.text.square.fill", hue: .red, title: "No health data yet",
                               message: platform == .mac
                                   ? "Open Fondation on your iPhone, connect Apple Health and tap Sync now."
                                   : "Send daily Apple Health summaries to your Mac.",
                               actionTitle: model.phoneSync != nil ? (model.syncing ? "Syncing…" : "Sync now") : nil,
                               action: model.phoneSync != nil && !model.syncing ? { Task { await model.syncNow() } } : nil)
                Rectangle().fill(DataSurface.separator(scheme)).hairlineHeight()
                HealthSyncFlow(platform: platform)
                    .padding(.top, 8)
            }
        }
    }
}

// MARK: - Suggestions

/// The suggestion cards, in a grid that wraps with the width (no horizontal scrolling).
struct HealthPromptGrid: View {
    let platform: HealthPlatform
    let asking: String?
    let onTap: (HealthPrompt) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DataMetrics.gridSpacing) {
            SectionHeader("Ask about your health",
                          subtitle: "Starts a chat with a summary of the categories you allow")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: platform == .mac ? 240 : 160), spacing: DataMetrics.gridSpacing, alignment: .top)],
                      alignment: .leading, spacing: DataMetrics.gridSpacing) {
                ForEach(HealthPrompt.all) { p in
                    HealthPromptCard(prompt: p, asking: asking == p.title) { onTap(p) }
                        .disabled(asking != nil)
                }
            }
        }
    }
}

extension HealthPrompt {
    /// The hue of the category the question is about.
    var hue: DataHue {
        switch colorSlot {
        case 6: .green
        case 7: .purple
        case 8: .red
        case 2: .orange
        case 3: .teal
        default: .accent
        }
    }
}

/// A suggestion as a solid card: the symbol in its hue, the title, one line of detail, an arrow
/// (a spinner while the chat starts).
struct HealthPromptCard: View {
    let prompt: HealthPrompt
    let asking: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    /// A stethoscope fills more of its circle than the other symbols, so it stops earlier.
    static func symbol(_ prompt: HealthPrompt) -> some View {
        DataSymbolTile(prompt.symbol, hue: prompt.hue, style: .body, side: 36)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Self.symbol(prompt)
                    Spacer()
                    if asking {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.right")
                            .textFont(.style(.footnote, weight: .bold))
                            .foregroundStyle(DataSurface.tertiary(scheme))
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(prompt.title)
                        .textFont(.style(.subheadline, weight: .semibold))
                        .foregroundStyle(DataSurface.primary(scheme))
                        .lineLimit(1)
                    Text(prompt.detail)
                        .textFont(DataType.caption)
                        .foregroundStyle(DataSurface.secondary(scheme))
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(DataMetrics.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dataCardSurface(scheme)
            .contentShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        }
        .buttonStyle(DataCardPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Starts a chat with your health summary attached")
    }
}

