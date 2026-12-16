import SwiftUI

// Opt-in screen of the Health page: what happens to the data, which categories agents may read,
// then "Turn on Health". Health is off by default.

/// The mark of the Health section: a white heart on a warm gradient tile.
struct HealthGlyph: View {
    var size: CGFloat = 64
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let top = HealthPalette.slot(5, scheme), bottom = HealthPalette.slot(8, scheme)
        RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
            .fill(LinearGradient(colors: [top, bottom], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 0.5)
            )
            .overlay(
                Image(systemName: "heart.fill")
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(.white)
            )
            .frame(width: size, height: size)
            .shadow(color: bottom.opacity(scheme == .dark ? 0.35 : 0.28), radius: size * 0.25, y: size * 0.09)
            .accessibilityHidden(true)
    }
}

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
            .padding(.top, mac ? 48 : 24)
            .padding(.bottom, 40)
            .frame(maxWidth: mac ? 760 : 560)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(spacing: 16) {
            HealthGlyph(size: mac ? 64 : 56)
            VStack(spacing: 8) {
                Text("Health")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(T3.textStrong(scheme))
                Text("See your Apple Health trends in Fondation and ask your agents about them.")
                    .font(.system(size: 15))
                    .foregroundStyle(T3.textMuted(scheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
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

    @ViewBuilder private var promises: some View {
        if mac {
            HStack(alignment: .top, spacing: 12) {
                ForEach(Self.promiseList, id: \.title) { p in promiseCard(p.symbol, p.title, p.text) }
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Self.promiseList, id: \.title) { p in promiseCard(p.symbol, p.title, p.text) }
            }
        }
    }

    private func promiseCard(_ symbol: String, _ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(T3.accent(scheme))
                .frame(width: 32, height: 32)
                .background(Circle().fill(T3.accentSoft(scheme)))
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(T3.textStrong(scheme))
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(T3.textMuted(scheme))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
        .accessibilityElement(children: .combine)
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
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(T3.textMuted(scheme))
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 8)
                HealthAllNone(all: allowed.count == total, none: allowed.isEmpty,
                              onAll: { set(HealthMetric.allCases, true) },
                              onNone: { set(HealthMetric.allCases, false) })
            }
            .padding(16)
            Rectangle().fill(T3.divider(scheme)).frame(height: 0.5)
            VStack(alignment: .leading, spacing: 20) {
                ForEach(HealthSection.allCases) { s in group(s) }
            }
            .padding(16)
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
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
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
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
                Image(systemName: mac ? "iphone" : "checkmark.shield")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3.textMuted(scheme))
                    .frame(width: 20)
                Text(platform == .phone
                     ? "Next, iOS asks which Apple Health types Fondation may read. You can change that later in Settings, Health, Data Access."
                     : "Then open Fondation on your iPhone, go to Health and connect Apple Health. The Mac has no Health data of its own.")
                    .font(.system(size: 12))
                    .foregroundStyle(T3.textMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(T3.pill(scheme).opacity(0.5)))

            if showHow {
                HealthSyncFlow(platform: platform, still: still)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Button {
                working = true
                Task { await model.turnOn(allowing: allowed); working = false }
            } label: {
                HStack(spacing: 8) {
                    if working { ProgressView().controlSize(.small) }
                    Text("Turn on Health").font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: mac ? 320 : .infinity)
                .frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(T3.textStrong(scheme)))
                .foregroundStyle(T3.canvas(scheme))
                .contentShape(Rectangle())
            }
            .buttonStyle(HealthPressStyle())
            .disabled(working)
            .keyboardShortcut(.defaultAction)

            Button {
                withAnimation(.snappy(duration: 0.25)) { showHow.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Text(showHow ? "Hide how sync works" : "How sync works")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showHow ? 180 : 0))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3.accent(scheme))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let e = model.error {
                Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// "All" and "None" as a small two-part control.
struct HealthAllNone: View {
    let all: Bool
    let none: Bool
    let onAll: () -> Void
    let onNone: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            part("All", active: all, action: onAll)
            part("None", active: none, action: onNone)
        }
        .padding(2)
        .background(Capsule().fill(T3.pill(scheme)))
    }

    private func part(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? T3.textStrong(scheme) : T3.textMuted(scheme))
                .padding(.horizontal, 12)
                .frame(height: 24)
                .background(Capsule().fill(active ? T3.cardBg(scheme) : .clear).shadow(color: .black.opacity(active ? 0.12 : 0), radius: 1, y: 0.5))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title == "All" ? "Allow every category" : "Allow no category")
        .accessibilityAddTraits(active ? .isSelected : [])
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
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let on = configuration.isOn
        let color = HealthPalette.color(metric, scheme)
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 12) {
                Image(systemName: metric.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(on ? color : T3.textDim(scheme))
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(on ? color.opacity(scheme == .dark ? 0.18 : 0.12) : T3.pill(scheme).opacity(0.6)))
                Text(metric.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(on ? T3.textStrong(scheme) : T3.textMuted(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(on ? T3.accent(scheme) : T3.textDim(scheme))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 8)
            .padding(.trailing, 4)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(T3.pill(scheme).opacity(on ? (hover ? 0.7 : 0.45) : (hover ? 0.35 : 0)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(T3.cardBorder(scheme).opacity(on ? 0.35 : 0.6), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(HealthPressStyle())
        .onHover { hover = $0 }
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
