import SwiftUI

// Opt-in screen of the Health page: what happens to the data, which categories agents may read,
// then "Turn on Health". Health is off by default.

/// Health is off by default: this screen says what happens and lets the user pick what agents read.
struct HealthOptInView: View {
    let model: HealthModel
    let platform: HealthPlatform
    var still = false
    @State private var allowed: Set<HealthMetric> = Set(HealthMetric.allCases)
    @State private var working = false
    @State private var showHow = false
    @Environment(\.colorScheme) private var scheme

    private var mac: Bool { platform == .mac }

    var body: some View {
        HealthScroll(still: still) {
            VStack(alignment: .leading, spacing: 32) {
                hero
                promises
                access
                footer
            }
            .padding(.horizontal, mac ? 40 : 16)
            .padding(.top, mac ? 48 : 8)
            .padding(.bottom, 40)
            .frame(maxWidth: mac ? 760 : 560)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Hero

    /// One line under the title. The iPhone shows the title in its navigation bar.
    private var hero: some View {
        VStack(alignment: mac ? .center : .leading, spacing: 12) {
            RingGauge([
                RingValue(label: "Activity", value: 0.82, goal: 1, hue: .orange),
                RingValue(label: "Heart", value: 0.64, goal: 1, hue: .red),
                RingValue(label: "Sleep", value: 0.74, goal: 1, hue: .purple),
            ], diameter: mac ? 112 : 88) {
                Image(systemName: "heart.fill").glyphFont(mac ? 22 : 17, weight: .semibold)
                    .foregroundStyle(DataHue.red.ink(scheme))
            }
            .accessibilityHidden(true)
            if mac {
                Text("Health")
                    .textFont(28, weight: .bold)
                    .foregroundStyle(DataSurface.primary(scheme))
                    .padding(.top, 4)
            }
            Text("See your Apple Health trends in Fondation and ask your agents about them.")
                .textFont(.style(.body))
                .foregroundStyle(DataSurface.secondary(scheme))
                .multilineTextAlignment(mac ? .center : .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: mac ? .center : .leading)
    }

    // MARK: Promises

    private static let promiseList: [(symbol: String, hue: DataHue, title: String, text: String)] = [
        ("iphone.and.arrow.forward", .blue, "Stays on your devices",
         "Your iPhone sends daily totals and averages to your own Mac over Fondation Connect. Raw samples stay on the phone. Nothing goes to any cloud."),
        ("lock.shield.fill", .accent, "You choose what agents read",
         "Agents only see the categories you allow below, through a read-only tool. Every read is listed in Accounts."),
        ("hand.raised.fill", .mint, "Read only, delete anytime",
         "Fondation never writes to Apple Health. Delete the synced data or turn Health off at any time."),
    ]

    /// The three promises as rows of one card.
    private var promises: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(Self.promiseList.enumerated()), id: \.offset) { i, p in
                if i > 0 { Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5).padding(.leading, 64) }
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: p.symbol)
                        .textFont(.style(.subheadline, weight: .semibold))
                        .foregroundStyle(p.hue.ink(scheme))
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(p.hue.wash(scheme)))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(p.title)
                            .textFont(.style(.subheadline, weight: .semibold))
                            .foregroundStyle(DataSurface.primary(scheme))
                        Text(p.text)
                            .textFont(.style(.footnote))
                            .foregroundStyle(DataSurface.secondary(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
                .accessibilityElement(children: .combine)
            }
        }
        .healthSurface(scheme)
    }

    // MARK: Categories

    private var access: some View {
        let total = HealthMetric.allCases.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agents may read")
                        .textFont(.style(.subheadline, weight: .semibold))
                        .foregroundStyle(DataSurface.primary(scheme))
                    Text("\(allowed.count) of \(total) categories allowed")
                        .textFont(.style(.footnote).monospacedDigit())
                        .foregroundStyle(DataSurface.secondary(scheme))
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 8)
                HealthAllNone(all: allowed.count == total, none: allowed.isEmpty,
                              onAll: { set(HealthMetric.allCases, true) },
                              onNone: { set(HealthMetric.allCases, false) })
            }
            .padding(16)
            Divider()
            VStack(alignment: .leading, spacing: 24) {
                ForEach(HealthSection.allCases) { s in group(s) }
            }
            .padding(16)
        }
        .healthSurface(scheme)
    }

    private func group(_ s: HealthSection) -> some View {
        let on = s.metrics.filter { allowed.contains($0) }.count
        let columns = [GridItem(.adaptive(minimum: mac ? 220 : 240), spacing: 8, alignment: .top)]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: s.symbol).textFont(DataType.captionStrong).foregroundStyle(s.hue.ink(scheme))
                    .accessibilityHidden(true)
                Text(s.title)
                    .textFont(DataType.captionStrong)
                    .foregroundStyle(s.hue.ink(scheme))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if s.metrics.count > 1 {
                    Button { set(s.metrics, on != s.metrics.count) } label: {
                        Text(on == s.metrics.count ? "None" : "All")
                            #if os(iOS)
                            // 44 pt touch target (it measured 31 x 14 pt, BT1); the header keeps its height.
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                            .padding(.vertical, -15)
                            #endif
                    }
                        .buttonStyle(.plain)
                        .textFont(.style(.caption, weight: .medium))
                        .foregroundStyle(DataSurface.secondary(scheme))
                        .accessibilityLabel(on == s.metrics.count ? "Allow no \(s.title) categories" : "Allow every \(s.title) category")
                }
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 4) {
                ForEach(s.metrics) { m in
                    Toggle(m.title, isOn: Binding(get: { allowed.contains(m) }, set: { on in set([m], on) }))
                        .toggleStyle(HealthCategoryTileStyle(metric: m))
                }
            }
        }
    }

    private func set(_ metrics: [HealthMetric], _ on: Bool) {
        withAnimation(.snappy(duration: 0.2)) {
            if on { allowed.formUnion(metrics) } else { allowed.subtract(metrics) }
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Text(platform == .phone
                     ? "Next, iOS asks which Apple Health types Fondation may read. You can change that later in Settings, Health, Data Access."
                     : "Then open Fondation on your iPhone, go to Health and connect Apple Health. The Mac has no Health data of its own.")
                    .textFont(.style(.footnote))
                    .foregroundStyle(DataSurface.secondary(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

            if showHow {
                HealthSyncFlow(platform: platform)
                    .padding(16)
                    .healthSurface(scheme)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Button {
                working = true
                Task { await model.turnOn(allowing: allowed); working = false }
            } label: {
                HStack(spacing: 8) {
                    if working { ProgressView().controlSize(.small) }
                    Text("Turn on Health").textFont(.style(.subheadline, weight: .semibold))
                }
                .frame(maxWidth: mac ? 320 : .infinity)
            }
            .healthButton(prominent: true)
            .controlSize(.large)
            .disabled(working)
            .keyboardShortcut(.defaultAction)

            Button {
                withAnimation(.snappy(duration: 0.25)) { showHow.toggle() }
            } label: {
                Text(showHow ? "Hide how sync works" : "How sync works")
                    .textFont(.style(.subheadline))
            }
            .buttonStyle(.borderless)

            if let e = model.error {
                Label(e, systemImage: "exclamationmark.triangle").textFont(.style(.caption)).foregroundStyle(DataSurface.secondary(scheme))
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// "All" and "None" as two plain text buttons; the one already in effect is disabled.
struct HealthAllNone: View {
    let all: Bool
    let none: Bool
    let onAll: () -> Void
    let onNone: () -> Void

    var body: some View {
        HStack(spacing: Self.spacing) {
            Button(action: onAll) { target("All") }.disabled(all).accessibilityLabel("Allow every category")
            Button(action: onNone) { target("None") }.disabled(none).accessibilityLabel("Allow no category")
        }
        .buttonStyle(.borderless)
        .textFont(.style(.subheadline))
    }

    #if os(iOS)
    // A 44 pt touch target around each word (they measured 17 x 18 and 37 x 18 pt, BT1).
    private static let spacing: CGFloat = 0
    private func target(_ title: String) -> some View {
        Text(title).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
    #else
    private static let spacing: CGFloat = 16
    private func target(_ title: String) -> some View { Text(title) }
    #endif
}

/// A category as a selectable tile: colored icon, name, check on the right.
struct HealthCategoryTileStyle: ToggleStyle {
    let metric: HealthMetric
    func makeBody(configuration: Configuration) -> some View {
        HealthCategoryTile(metric: metric, configuration: configuration)
    }
}

private struct HealthCategoryTile: View {
    let metric: HealthMetric
    let configuration: ToggleStyleConfiguration
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let on = configuration.isOn
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 12) {
                Image(systemName: metric.symbol)
                    .textFont(.style(.subheadline, weight: .semibold))
                    .foregroundStyle(metric.hue.ink(scheme))
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(metric.hue.wash(scheme)))
                Text(metric.title)
                    .textFont(.style(.subheadline))
                    .foregroundStyle(on ? DataSurface.primary(scheme) : DataSurface.secondary(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .glyphFont(20)
                    .foregroundStyle(on ? DataHue.accent.mark(scheme) : DataSurface.tertiary(scheme))
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(HealthPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metric.title)
        .accessibilityValue(on ? "Allowed" : "Not allowed")
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// Instant press feedback: a slight scale down while held.
struct HealthPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.snappy(duration: 0.12), value: configuration.isPressed)
    }
}
