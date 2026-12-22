import Observation
import SwiftUI

// The agent's plan in the chat, in one design per kind of device.
//
// FPlanCard        picks the design and reads where the plan stands (live, still, carried over).
// FPlanDeskCard    Mac: dense, every step in view, joined by a thin rail; the header folds it.
// FPlanTouchCard   iPhone, iPad: one row with a ring cut in steps; a tap opens 44 pt rows. Open from
//                  the start where there is room (iPad, an unfolded iPhone Duo).
//
// A plan with steps left follows the user's next message while the agent works, as "Plan from before
// your last message", until the agent posts a new one (TimelinePlanRows.arranged).

// MARK: - Placement

/// Where a plan row stands.
public enum FPlanPlace: Equatable, Sendable {
    /// The plan of the running turn.
    case live
    /// A plan of a turn that is over: nothing turns.
    case still
    /// The plan from before the last message, shown in the running turn.
    case carried
}

extension TimelinePlanRows {
    private static let carriedPrefix = "plan_carried_"
    private static let movedPrefix = "plan_moved_"

    /// The items to group into blocks: one plan per turn, no empty plan, and the open plan that the
    /// last message left above it moved to the running turn.
    public static func arranged(_ items: [TurnItem], workingRunId: String?) -> [TurnItem] {
        // An emptied plan leaves last: while it is there, the older plan it replaced is not carried over.
        var items = followingLastMessage(latestPerRun(items), workingRunId: workingRunId)
        if items.contains(where: isEmptyPlan) { items.removeAll(where: isEmptyPlan) }
        return items
    }

    public static func place(_ item: TurnItem, workingRunId: String?) -> FPlanPlace {
        if item.id.hasPrefix(carriedPrefix) { return .carried }
        return workingRunId != nil && item.runId == workingRunId ? .live : .still
    }

    /// Id of the plan itself, the same wherever its row is.
    public static func sourceId(_ item: TurnItem) -> String {
        for prefix in [carriedPrefix, movedPrefix] where item.id.hasPrefix(prefix) {
            return String(item.id.dropFirst(prefix.count))
        }
        return item.id
    }

    private static func isPlan(_ item: TurnItem) -> Bool { item.kind.type == "todo_list" }
    private static func isEmptyPlan(_ item: TurnItem) -> Bool { isPlan(item) && (item.kind.items ?? []).isEmpty }

    private static func followingLastMessage(_ items: [TurnItem], workingRunId: String?) -> [TurnItem] {
        guard let run = workingRunId,
              let sent = items.lastIndex(where: { $0.kind.type == "user_message" }),
              let at = items[..<sent].lastIndex(where: isPlan),
              !items[sent...].contains(where: isPlan) else { return items }
        let plan = items[at], message = items[sent]
        // Only the plan of this turn or of the one just before: an agent that worked a whole turn
        // without its plan has left it.
        let start = items.firstIndex { $0.runId == run } ?? sent
        let before = items[..<start].last { $0.kind.type == "user_message" }?.runId
        guard plan.runId == run || plan.runId == before,
              FChecklist.steps(plan.kind.items ?? []).contains(where: { $0.state != .done }) else { return items }
        // The agent worked on it since a message sent during the turn: still the live plan.
        let live = plan.runId == run && plan.updatedAtMs > message.createdAtMs
        // It takes the run and the dates of the turn it joins: grouped with it, no day divider.
        let moved = TurnItem(id: (live ? movedPrefix : carriedPrefix) + plan.id, threadId: plan.threadId, runId: run,
                             ordinal: items[items.count - 1].ordinal, createdAtMs: message.createdAtMs,
                             updatedAtMs: plan.updatedAtMs, kind: plan.kind)
        var out = items
        out.remove(at: at)
        out.append(moved)
        return out
    }
}

// MARK: - Content

/// Progress of a plan, in the words of its card.
public struct FPlanSummary: Equatable, Sendable {
    public let total: Int
    public let done: Int
    /// Number, from 1, of the step at hand: the one running, else the next to do. Nil once all is done.
    public let current: Int?
    public let currentTitle: String?

    public init(_ steps: [FChecklistStep]) {
        total = steps.count
        done = steps.filter { $0.state == .done }.count
        let step = steps.first { $0.state == .active } ?? steps.first { $0.state == .pending }
        current = step.map { $0.id + 1 }
        currentTitle = step?.title
    }

    public var allDone: Bool { current == nil }
    /// "1 of 5", then "All done".
    public var count: String { allDone ? "All done" : "\(done) of \(total)" }
}

/// Plans the user folded or opened. Kept outside the row: a live plan's row is rebuilt at each step,
/// and it changes place when the user writes.
@Observable @MainActor public final class PlanFolds {
    public static let shared = PlanFolds()
    private var open: [String: Bool] = [:]

    public init() {}

    public func isOpen(_ planId: String, byDefault: Bool) -> Bool { open[planId] ?? byDefault }
    public func set(_ value: Bool, _ planId: String) { open[planId] = value }
}

// MARK: - Card

/// The plan of a `todo_list` item, in the design of the device.
public struct FPlanCard: View {
    @Environment(\.timelineWorkingRunId) private var workingRunId
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    let item: TurnItem

    public init(item: TurnItem) { self.item = item }

    public var body: some View {
        let steps = FChecklist.steps(item.kind.items ?? [])
        let place = TimelinePlanRows.place(item, workingRunId: workingRunId)
        let id = TimelinePlanRows.sourceId(item)
        #if os(iOS)
        FPlanTouchCard(planId: id, steps: steps, place: place, opensByDefault: sizeClass == .regular)
        #else
        FPlanDeskCard(planId: id, steps: steps, place: place)
        #endif
    }
}

/// Card surface that follows the theme: a faint fill of the text color and a hairline.
private struct FPlanSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let radius: CGFloat
    let fill: Double

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(FStyle.fg(scheme).opacity(fill)))
            .clipShape(shape)
            .overlay(shape.strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Plan")
    }
}

private extension FChecklistStep {
    /// Every tone keeps at least 4.5:1 on the card: a done step is still read.
    func color(_ scheme: ColorScheme) -> Color {
        switch state {
        case .active: FStyle.fg(scheme)
        case .done: FStyle.textMuted(scheme)
        case .pending: FStyle.fgMuted(scheme)
        }
    }

    func spoken(_ place: FPlanPlace) -> String {
        switch state {
        case .active: place == .live ? "In progress" : "Paused"
        case .done: "Done"
        case .pending: "To do"
        }
    }
}

// MARK: - Mac

struct FPlanDeskCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let planId: String
    let steps: [FChecklistStep]
    let place: FPlanPlace
    @State private var folds = PlanFolds.shared
    @State private var hovering = false

    private var open: Bool { folds.isOpen(planId, byDefault: true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps) { FPlanDeskRow(step: $0, place: place, last: $0.id == steps.count - 1) }
                }
                .padding(.top, 4)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .modifier(FPlanSurface(radius: 12, fill: scheme == .dark ? 0.025 : 0.02))
    }

    private var header: some View {
        let summary = FPlanSummary(steps)
        let title = place == .carried ? "Plan from before your last message" : "Plan"
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { folds.set(!open, planId) }
        } label: {
            HStack(spacing: 8) {
                Text(title).foregroundStyle(FStyle.textMuted(scheme))
                // Folded, the header still says what the agent is on.
                if !open, let step = summary.currentTitle {
                    Text(step).foregroundStyle(FStyle.fg(scheme)).truncationMode(.tail)
                }
                Spacer(minLength: 8)
                Text(summary.count).font(.system(size: 12)).monospacedDigit().foregroundStyle(FStyle.textMuted(scheme))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hovering ? FStyle.fg(scheme) : FStyle.textDim(scheme))
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .font(.system(size: 13))
            .lineLimit(1)
            .frame(minHeight: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(title), \(summary.count)")
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("fd.plan.toggle")
    }
}

/// One step: the indicator, a piece of rail down to the next one, the title.
private struct FPlanDeskRow: View {
    @Environment(\.colorScheme) private var scheme
    let step: FChecklistStep
    let place: FPlanPlace
    let last: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            FStepIndicator(state: step.state, still: place != .live)
                .frame(height: 16)
            Text(step.title)
                .font(.system(size: 13))
                .foregroundStyle(step.color(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
        }
        .padding(.vertical, 6)
        .background(alignment: .topLeading) {
            if !last {
                // From under this indicator to the top of the next one, however tall the title is.
                Rectangle().fill(FStyle.fg(scheme).opacity(0.14)).frame(width: 1)
                    .padding(.top, 23).padding(.bottom, -5)
                    .offset(x: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(step.title)
        .accessibilityValue(step.spoken(place))
    }
}

// MARK: - iPhone, iPad

struct FPlanTouchCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var titleSize: CGFloat = 16
    @ScaledMetric(relativeTo: .footnote) private var noteSize: CGFloat = 13
    let planId: String
    let steps: [FChecklistStep]
    let place: FPlanPlace
    let opensByDefault: Bool
    @State private var folds = PlanFolds.shared

    private var open: Bool { folds.isOpen(planId, byDefault: opensByDefault) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if open {
                ForEach(steps) { row($0) }
                    .transition(.opacity)
            }
        }
        .modifier(FPlanSurface(radius: 20, fill: scheme == .dark ? 0.065 : 0.025))
    }

    private var header: some View {
        let summary = FPlanSummary(steps)
        let position = summary.current.map { "step \($0) of \(summary.total)" } ?? "all done"
        let title = open ? "Plan, \(position)" : summary.currentTitle ?? "Plan, all done"
        let note = place == .carried ? "From before your last message"
            : summary.allDone ? (summary.total == 1 ? "1 step" : "\(summary.total) steps")
            : open ? "\(summary.done) of \(summary.total) done"
            : "Plan, \(position)"
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { folds.set(!open, planId) }
        } label: {
            HStack(spacing: 12) {
                FPlanRing(steps: steps, current: summary.current)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: titleSize))
                        .foregroundStyle(FStyle.fg(scheme))
                        // Folded, a long step stays on one line: a tap shows it whole.
                        .lineLimit(open || typeSize.isAccessibilitySize ? nil : 1)
                    Text(note)
                        .font(.system(size: noteSize))
                        .foregroundStyle(FStyle.textMuted(scheme))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FStyle.textDim(scheme))
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(note)")
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("fd.plan.toggle")
    }

    private func row(_ step: FChecklistStep) -> some View {
        HStack(spacing: 12) {
            FStepIndicator(state: step.state, size: 18, still: place != .live)
                .frame(width: FPlanRing.size)
            Text(step.title)
                .font(.system(size: titleSize))
                .foregroundStyle(step.color(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .top) {
            Rectangle().fill(FStyle.hairline(scheme)).frame(height: 1).padding(.leading, 26 + FPlanRing.size)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(step.title)
        .accessibilityValue(step.spoken(place))
    }
}

/// Ring with one arc per step: full when done, half lit for the step at hand, faint for the rest. The
/// number of that step is in the middle, a check once all is done. Past 12 steps the gaps close up.
struct FPlanRing: View {
    static let size: CGFloat = 34
    @Environment(\.colorScheme) private var scheme
    let steps: [FChecklistStep]
    let current: Int?

    var body: some View {
        let fg = FStyle.fg(scheme)
        ZStack {
            Canvas { context, size in
                let width: CGFloat = 2.6
                let slot = 360 / Double(max(steps.count, 1))
                // Round caps reach about 5 degrees past each end of an arc.
                let gap = steps.count > 12 || steps.count < 2 ? 0 : 22.0
                for step in steps {
                    let start = -90 + slot * Double(step.id) + gap / 2
                    let arc = Path { p in
                        p.addArc(center: CGPoint(x: size.width / 2, y: size.height / 2), radius: (size.width - width) / 2 - 1,
                                 startAngle: .degrees(start), endAngle: .degrees(start + max(slot - gap, 2)), clockwise: false)
                    }
                    let lit = step.state == .done ? 1 : step.id + 1 == current ? 0.5 : 0.16
                    context.stroke(arc, with: .color(fg.opacity(lit)), style: StrokeStyle(lineWidth: width, lineCap: gap > 0 ? .round : .butt))
                }
            }
            if let current {
                Text("\(current)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
            } else {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
            }
        }
        .foregroundStyle(fg)
        .frame(width: Self.size, height: Self.size)
        .accessibilityHidden(true)
    }
}
