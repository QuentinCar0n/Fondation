import SwiftUI

// [bots] A row of a bot's day timeline. The shared `TimelineRow` (DataVisuals, owned by the data
// visual language) keeps a time column sized for "23:00"; a bot's times follow the user's clock,
// so under a 12 hour clock "12:31 AM" wrapped onto two lines. This row is the same row with a time
// column as wide as the user's clock needs, on one line. Reported for DataVisuals (Wave 2 of
// docs/design/2026-12-19-bots-review.md).

struct BotTimelineRow<Trailing: View>: View {
    let time: String
    let title: String
    let detail: String?
    let hue: DataHue
    let symbol: String?
    let isFirst: Bool
    let isLast: Bool
    let trailing: Trailing
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .footnote) private var narrow: CGFloat = 52
    @ScaledMetric(relativeTo: .footnote) private var wide: CGFloat = 70

    init(time: String, title: String, detail: String? = nil, hue: DataHue, symbol: String? = nil,
         isFirst: Bool = false, isLast: Bool = false, @ViewBuilder trailing: () -> Trailing) {
        self.time = time
        self.title = title
        self.detail = detail
        self.hue = hue
        self.symbol = symbol
        self.isFirst = isFirst
        self.isLast = isLast
        self.trailing = trailing()
    }

    /// True when the user's clock shows AM and PM.
    static var twelveHour: Bool {
        (DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .autoupdatingCurrent) ?? "").contains("a")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(time)
                .font(DataType.caption)
                .foregroundStyle(DataSurface.secondary(scheme))
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: Self.twelveHour ? wide : narrow, alignment: .trailing)
                .padding(.top, 2)
            rail
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(.subheadline, weight: .semibold)).foregroundStyle(DataSurface.primary(scheme))
                if let detail {
                    Text(detail).font(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, isLast ? 0 : 16)
            Spacer(minLength: 8)
            trailing
        }
        .accessibilityElement(children: .combine)
    }

    private var rail: some View {
        VStack(spacing: 0) {
            Rectangle().fill(isFirst ? .clear : DataSurface.separator(scheme)).frame(width: 2, height: 4)
            ZStack {
                Circle().fill(hue.wash(scheme)).frame(width: symbol == nil ? 14 : 22, height: symbol == nil ? 14 : 22)
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(hue.ink(scheme))
                } else {
                    Circle().fill(hue.mark(scheme)).frame(width: 8, height: 8)
                }
            }
            Rectangle().fill(isLast ? .clear : DataSurface.separator(scheme)).frame(width: 2).frame(maxHeight: .infinity)
        }
        .frame(width: 22)
        .accessibilityHidden(true)
    }
}
