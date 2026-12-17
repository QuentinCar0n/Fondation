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
        VStack(alignment: mac ? .center : .leading, spacing: 8) {
            if mac {
                Image(systemName: "heart.text.square")
                    .font(.system(size: 40))
                    .foregroundStyle(T3.textMuted(scheme))
                    .accessibilityHidden(true)
                Text("Health")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(T3.textStrong(scheme))
            }
            Text("See your Apple Health trends in Fondation and ask your agents about them.")
                .font(.system(size: 15))
                .foregroundStyle(T3.textMuted(scheme))
                .multilineTextAlignment(mac ? .center : .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: mac ? .center : .leading)
    }

    // MARK: Promises

    private static let promiseList: [(symbol: String, title: String, text: String)] = [
        ("iphone.and.arrow.forward", "Stays on your devices",
         "Your iPhone sends daily totals and averages to your own Mac over Fondation Connect. Raw samples stay on the phone. Nothing goes to any cloud."),
        ("lock.shield", "You choose what agents read",
         "Agents only see the categories you allow below, through a read-only tool. Every read is listed in Accounts."),
        ("trash", "Read only, delete anytime",
         "Fondation never writes to Apple Health. Delete the synced data or turn Health off at any time."),
    ]

    /// The three promises as rows of one card.
    private var promises: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(Self.promiseList.enumerated()), id: \.offset) { i, p in
                if i > 0 { Divider().padding(.leading, 52) }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: p.symbol)
                        .font(.system(size: 15))
                        .foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(p.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(T3.textStrong(scheme))
                        Text(p.text)
                            .font(.system(size: 13))
                            .foregroundStyle(T3.textMuted(scheme))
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
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(T3.textStrong(scheme))
                    Text("\(allowed.count) of \(total) categories allowed")
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(T3.textMuted(scheme))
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
                Text(s.title.uppercased())
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(T3.textMuted(scheme))
                Spacer(minLength: 8)
                if s.metrics.count > 1 {
                    Button(on == s.metrics.count ? "None" : "All") { set(s.metrics, on != s.metrics.count) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(T3.textMuted(scheme))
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
                    .font(.system(size: 13))
                    .foregroundStyle(T3.textMuted(scheme))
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
                    Text("Turn on Health").font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: mac ? 320 : .infinity)
            }
            .healthGlassButton(prominent: true)
            .controlSize(.large)
            .disabled(working)
            .keyboardShortcut(.defaultAction)

            Button {
                withAnimation(.snappy(duration: 0.25)) { showHow.toggle() }
            } label: {
                Text(showHow ? "Hide how sync works" : "How sync works")
                    .font(.system(size: 15))
            }
            .buttonStyle(.borderless)

            if let e = model.error {
                Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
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
        HStack(spacing: 16) {
            Button("All", action: onAll).disabled(all).accessibilityLabel("Allow every category")
            Button("None", action: onNone).disabled(none).accessibilityLabel("Allow no category")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 15))
    }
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
                    .font(.system(size: 15))
                    .foregroundStyle(T3.textMuted(scheme))
                    .frame(width: 24)
                Text(metric.title)
                    .font(.system(size: 15))
                    .foregroundStyle(on ? T3.textStrong(scheme) : T3.textMuted(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(on ? T3.accent(scheme) : T3.textDim(scheme))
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
