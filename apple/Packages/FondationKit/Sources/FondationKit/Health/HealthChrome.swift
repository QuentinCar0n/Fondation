import SwiftUI

// Shared chrome of the Health page, on the data visual language
// (docs/design/2026-12-19-data-visual-language.md): one hue per category, solid cards, solid
// buttons (no glass on data screens), and the iPhone navigation bar (system large title, system
// toolbar items, system back button).

public extension HealthSection {
    /// The category's hue, the same on the card, the chart, the detail and the setup tile.
    var hue: DataHue {
        switch self {
        case .activity: .orange
        case .heart: .red
        case .sleep: .purple
        case .body: .blue
        case .mindfulness: .mint
        case .workouts: .green
        }
    }
}

public extension HealthMetric {
    /// One hue per category: a metric wears its section's hue.
    var hue: DataHue { section.hue }

    /// Up is good for activity and sleep, down is good for resting and walking heart rate; body
    /// measurements have no direction without a goal.
    var higherIsBetter: Bool? {
        switch self {
        case .steps, .activeEnergy, .exerciseMinutes, .sleep, .mindfulMinutes, .workouts, .hrv: true
        case .restingHeartRate, .walkingHeartRate: false
        case .heartRate, .weight, .bodyFat, .leanBodyMass, .waist: nil
        }
    }

    /// The value as number and unit runs for `MetricTile` (display units in, sleep in hours).
    var parts: @Sendable (Double) -> [DataValuePart] {
        let m = self
        switch m {
        case .sleep: return { hours in DataValueFormat.minutes(hours * 60) }
        default:
            return { v in [DataValuePart(m.format(v, unit: false), m.unit == "%" ? "%" : m.unit)] }
        }
    }

    /// Bars for daily totals, a line for measurements.
    var trendStyle: TrendChart.Style { kind == .total ? .bar : .line }
}

extension View {
    /// The card surface of the Health page (the shared data card surface).
    func healthSurface(_ scheme: ColorScheme, radius: CGFloat = DataMetrics.cardRadius) -> some View {
        dataCardSurface(scheme, radius: radius)
    }

    /// A solid button: the accent capsule for the one primary action, a neutral capsule otherwise.
    /// Data screens carry no glass, so the Health page draws its own buttons.
    func healthButton(prominent: Bool = false) -> some View {
        buttonStyle(HealthSolidButtonStyle(prominent: prominent))
    }
}

struct HealthSolidButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func height(_ large: Bool) -> CGFloat {
        #if os(macOS)
        large ? 36 : 28
        #else
        large ? 50 : 36
        #endif
    }

    func makeBody(configuration: Configuration) -> some View {
        let large = size == .large || size == .extraLarge
        configuration.label
            .textFont(.style(large ? .body : .subheadline, weight: .semibold))
            .padding(.horizontal, large ? 20 : 14)
            .frame(minHeight: Self.height(large))
            .foregroundStyle(prominent ? FStyle.onAccent(scheme) : DataSurface.primary(scheme))
            .background(
                Capsule().fill(prominent ? DataHue.accent.mark(scheme) : DataSurface.inset(scheme))
            )
            .overlay(Capsule().fill(Color.black.opacity(configuration.isPressed ? 0.12 : 0)))
            .opacity(enabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(.snappy(duration: 0.14), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

/// iPhone and iPad: the page sits in the app's NavigationStack, so the title, the back button and
/// the toolbar items are the system ones (interactive swipe back). The Mac keeps its own header.
struct HealthNavChrome<Menu: View>: ViewModifier {
    let active: Bool
    let title: String
    let showsMenu: Bool
    let notes: PageInfoNotes
    @ViewBuilder let menu: () -> Menu
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        #if os(iOS)
        if active {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    if !notes.notes.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) { PageInfoNotesButton(pageTitle: title, notes: notes) }
                    }
                    if showsMenu {
                        ToolbarItem(placement: .topBarTrailing) {
                            SwiftUI.Menu { menu() } label: { Label("More", systemImage: "ellipsis") }
                                .tint(DataSurface.primary(scheme))
                        }
                    }
                }
        } else {
            content
        }
        #else
        content
        #endif
    }
}
