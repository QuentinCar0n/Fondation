import SwiftUI

// T3 `apps/web/src/components/chat/V2LifecycleRow.tsx` (HandoffRow, HandoffEndpoint, useModelSwitchNote)
// drawn by `TimelineSystemDivider.tsx` as a work-log row (`WorkLog.tsx` WorkLogRow): no rule, the
// 24 pt icon slot of the tool rows holding `ArrowRightLeftIcon`, the muted label "Context handoff",
// then the endpoints at 70 % opacity: provider mark (account badge when the account has a color or
// shares its driver with another account), model name in the provider color, `ArrowRightIcon`.
// A model change on the same account is T3's `modelSwitch` note: "Opus 5.5 → Sonnet 5.5", small and
// muted, right-aligned under the user message.

/// Logo of a provider instance, supplied by each app (the T3 marks live in the app targets).
public struct TimelineProviderLogo: Sendable {
    public let make: @MainActor @Sendable (_ instanceId: String, _ driverKind: String, _ size: CGFloat) -> AnyView
    public init(_ make: @escaping @MainActor @Sendable (_ instanceId: String, _ driverKind: String, _ size: CGFloat) -> AnyView) {
        self.make = make
    }
    static let fallback = TimelineProviderLogo { _, _, size in
        AnyView(Image(systemName: "sparkle").font(.system(size: size * 0.8)).foregroundStyle(.secondary)
            .frame(width: size, height: size))
    }
}

public extension EnvironmentValues {
    @Entry var timelineProviderLogo: TimelineProviderLogo = .fallback
}

/// One side of a handoff: an account (provider instance) and, when known, its model.
public struct TimelineHandoffEndpoint: Equatable, Sendable {
    public let instanceId: String
    public let model: String?
    public init(instanceId: String, model: String?) {
        self.instanceId = instanceId
        self.model = model
    }
}

/// How an endpoint reads: T3 `HandoffEndpoint` (model short name, else the account name).
struct TimelineHandoffLabels {
    let providers: [ProviderInstanceStatus]

    func provider(_ id: String) -> ProviderInstanceStatus? { providers.first { $0.instanceId == id } }
    func accountName(_ id: String) -> String { provider(id)?.label ?? id }
    func driverKind(_ id: String) -> String { provider(id)?.driverKind ?? id }

    /// T3 `getTriggerDisplayModelName`: "Opus 5.5" rather than "Claude Opus 5.5".
    func modelName(_ e: TimelineHandoffEndpoint) -> String? {
        guard let raw = e.model?.trimmingCharacters(in: .whitespaces), !raw.isEmpty, raw != "Default" else { return nil }
        let id = raw.split(separator: "|").last.map(String.init) ?? raw
        let label = provider(e.instanceId)?.models.first { $0.id == id }?.label ?? id
        return label.hasPrefix("Claude ") ? String(label.dropFirst(7)) : label
    }

    func label(_ e: TimelineHandoffEndpoint) -> String { modelName(e) ?? accountName(e.instanceId) }

    /// T3 `shouldShowInstanceBadge`: the account has a color, or another account shares its driver.
    func showsBadge(_ id: String) -> Bool {
        guard let p = provider(id) else { return false }
        if p.appearance.showsBadge { return true }
        return providers.filter { $0.driverKind == p.driverKind }.count > 1
    }

    /// Two accounts behind one label ("Opus 5.5" → "Opus 5.5"): the account name follows the model,
    /// so the change reads without the badge alone (Fondation, beyond T3's hover card).
    func needsAccount(_ e: TimelineHandoffEndpoint, among all: [TimelineHandoffEndpoint]) -> Bool {
        guard modelName(e) != nil else { return false }
        return all.contains { $0.instanceId != e.instanceId && label($0) == label(e) }
    }
}

/// T3 `providerTextColor`: Claude #d97757, Antigravity #5b87bf, the others in the text color.
func timelineProviderTextColor(_ driverKind: String) -> Color {
    let d = driverKind.lowercased()
    if d.contains("claude") { return Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255) }
    if d.contains("antigravity") { return Color(red: 0x5B / 255, green: 0x87 / 255, blue: 0xBF / 255) }
    return .primary
}

/// "Context handoff" row (T3 `HandoffRow`), in the feed and, `pending`, at its end before the next send.
public struct TimelineHandoffRow: View {
    @Environment(\.timelineProviderLogo) private var logo
    let from: [TimelineHandoffEndpoint]
    let to: TimelineHandoffEndpoint
    let providers: [ProviderInstanceStatus]
    var pending = false
    var failed = false
    @State private var shownAccount: (title: String, detail: String)?

    public init(from: [TimelineHandoffEndpoint], to: TimelineHandoffEndpoint, providers: [ProviderInstanceStatus],
                pending: Bool = false, failed: Bool = false) {
        self.from = from
        self.to = to
        self.providers = providers
        self.pending = pending
        self.failed = failed
    }

    #if os(iOS)
    private let textSize: CGFloat = 14
    #else
    private let textSize: CGFloat = 13
    #endif

    private var labels: TimelineHandoffLabels { TimelineHandoffLabels(providers: providers) }
    private var title: String { pending ? "Context handoff pending" : "Context handoff" }
    private var tint: Color { failed ? Color(red: 0.88, green: 0.11, blue: 0.28) : .secondary }

    public var body: some View {
        HStack(alignment: .center, spacing: 6) {
            // T3 WorkLogLine: 24 pt icon slot, lucide arrow-right-left at 16 px, `text-icon-muted`.
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: textSize - 1, weight: .regular))
                .foregroundStyle(failed ? AnyShapeStyle(tint) : AnyShapeStyle(.tertiary))
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            WrappingHStack(spacing: 6, lineSpacing: 2) {
                Text(title)
                    .font(.system(size: textSize))
                    .foregroundStyle(tint)
                    .fixedSize()
                // T3: one span per source endpoint, then the arrow with the destination; each wraps whole.
                ForEach(Array(from.enumerated()), id: \.offset) { i, e in
                    HStack(spacing: 2) {
                        endpoint(e)
                        if i < from.count - 1 { Text(",").font(.system(size: textSize)).accessibilityHidden(true) }
                    }
                    .opacity(0.7)
                }
                HStack(spacing: 6) {
                    if !from.isEmpty {
                        Image(systemName: "arrow.right")
                            .font(.system(size: textSize - 3, weight: .medium))
                            .foregroundStyle(tint)
                            .accessibilityHidden(true)
                    }
                    endpoint(to)
                }
                .opacity(0.7)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        #if os(iOS)
        .alert(shownAccount?.title ?? "", isPresented: Binding(get: { shownAccount != nil }, set: { if !$0 { shownAccount = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(shownAccount?.detail ?? "")
        }
        #endif
    }

    private var accessibilityText: String {
        let describe = { (e: TimelineHandoffEndpoint) in
            labels.modelName(e).map { "\(labels.accountName(e.instanceId)) \($0)" } ?? labels.accountName(e.instanceId)
        }
        let source = from.map(describe).joined(separator: ", ")
        return source.isEmpty ? "\(title), \(describe(to))" : "\(title), \(source) to \(describe(to))"
    }

    @ViewBuilder
    private func endpoint(_ e: TimelineHandoffEndpoint) -> some View {
        let label = labels.label(e)
        let account = labels.accountName(e.instanceId)
        let driver = labels.driverKind(e.instanceId)
        let badge = labels.showsBadge(e.instanceId)
        let content = HStack(spacing: 6) {
            mark(e.instanceId, driver: driver, badge: badge)
            Text(label)
                .font(.system(size: textSize, weight: .medium))
                .foregroundStyle(timelineProviderTextColor(driver))
                .lineLimit(1)
            if labels.needsAccount(e, among: from + [to]) {
                Text(account)
                    .font(.system(size: textSize))
                    .foregroundStyle(tint)
                    .lineLimit(1)
            }
        }
        #if os(iOS)
        // T3 mobile HandoffEndpoint: a press shows the model and the account.
        Button { shownAccount = (label, account) } label: { content.frame(minHeight: 24).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityHint("Show provider account")
        #else
        // T3 web: hover card "<account> · <model>".
        content.help("\(account) · \(label)")
        #endif
    }

    /// T3 `ProviderInstanceIcon size="compact"`: the logo dims to 60 % under the account badge.
    private func mark(_ id: String, driver: String, badge: Bool) -> some View {
        let p = labels.provider(id)
        let size: CGFloat = textSize
        return logo.make(id, driver, size)
            .opacity(badge ? 0.6 : 1)
            .overlay(alignment: .bottomTrailing) {
                if badge {
                    ProviderAccountBadge(name: p?.label ?? id, appearance: p?.appearance ?? ProviderAppearance(),
                                         size: max(9, size * 0.7))
                        .fixedSize()
                        .offset(x: size * 0.3, y: size * 0.3)
                }
            }
            .padding(.trailing, badge ? size * 0.25 : 0)
    }
}

/// T3 `useModelSwitchNote`: a same-account model change, "Opus 5.5 → Sonnet 5.5", right-aligned.
public struct TimelineModelSwitchNote: View {
    let from: TimelineHandoffEndpoint
    let to: TimelineHandoffEndpoint
    let providers: [ProviderInstanceStatus]

    public init(from: TimelineHandoffEndpoint, to: TimelineHandoffEndpoint, providers: [ProviderInstanceStatus]) {
        self.from = from
        self.to = to
        self.providers = providers
    }

    public var body: some View {
        let labels = TimelineHandoffLabels(providers: providers)
        let text = "\(labels.label(from)) → \(labels.label(to))"
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, 4)
            .accessibilityLabel("Model changed: \(labels.label(from)) to \(labels.label(to))")
    }
}

/// A `handoff` item of the feed: context handoff row, or model-switch note between equal accounts.
public struct TimelineHandoffItemRow: View {
    @Environment(\.timelineStore) private var store
    let item: TurnItem
    public init(item: TurnItem) { self.item = item }

    public var body: some View {
        let providers = store?.providers ?? []
        if item.isModelSwitch {
            TimelineModelSwitchNote(from: item.handoffFrom, to: item.handoffTo, providers: providers)
        } else {
            TimelineHandoffRow(from: [item.handoffFrom], to: item.handoffTo, providers: providers)
        }
    }
}

public extension TurnItem {
    /// A `handoff` item between two equal accounts: T3 `modelSwitch` note, not a context handoff.
    var isModelSwitch: Bool {
        kind.type == "handoff" && kind.fromProvider != nil && kind.fromProvider == kind.toProvider
    }
    var handoffFrom: TimelineHandoffEndpoint { .init(instanceId: kind.fromProvider ?? "", model: kind.fromModel) }
    var handoffTo: TimelineHandoffEndpoint { .init(instanceId: kind.toProvider ?? "", model: kind.toModel) }
}

/// Lays children in a row and wraps them under each other when the lane is too narrow
/// (T3 `flex flex-wrap gap-1.5`).
struct WrappingHStack: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let w = rows.map(\.width).max() ?? 0
        let h = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: min(w, proposal.width ?? w), height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.indices {
                let s = subviews[i].sizeThatFits(.unspecified)
                let fitted = min(s.width, bounds.width)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - s.height) / 2), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: fitted, height: s.height))
                x += fitted + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(.unspecified)
            let w = min(s.width, width)
            if !current.indices.isEmpty, current.width + spacing + w > width {
                rows.append(current)
                current = Row()
            }
            current.width += (current.indices.isEmpty ? 0 : spacing) + w
            current.height = max(current.height, s.height)
            current.indices.append(i)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
