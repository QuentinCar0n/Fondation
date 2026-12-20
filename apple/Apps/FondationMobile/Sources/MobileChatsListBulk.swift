import SwiftUI
import FondationKit

// Undo bar and selection bar of the chats list (MobileChatsList.swift), with the bulk action plan.

// MARK: - Undo notice

struct MobileUndoNotice: Identifiable {
    enum Kind { case settled, snoozed, unpinned, archived }
    let id = UUID()
    let kind: Kind
    let threads: [(String, Int64?)]

    /// Simple mode says "chat", like the rest of its list; advanced mode keeps "thread".
    func text(simple: Bool) -> String {
        let n = threads.count
        let one = simple ? "chat" : "thread", many = simple ? "chats" : "threads"
        let verb: String
        switch kind {
        case .settled: verb = "Settled"
        case .snoozed: verb = "Snoozed"
        case .unpinned: verb = "Unpinned"
        case .archived: verb = "Archived"
        }
        return n == 1 ? "\(verb) \(one)" : "\(verb) \(n) \(many)"
    }
}

struct MobileUndoNoticeView: View {
    let notice: MobileUndoNotice
    let onUndo: () -> Void
    @UIModeSetting private var uiMode
    var body: some View {
        HStack(spacing: 12) {
            Text(notice.text(simple: uiMode == .simple)).font(.scaled(15)).foregroundStyle(MStyle.fg)
            Spacer(minLength: 8)
            Button("Undo", action: onUndo).font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.primary)
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .background(.regularMaterial, in: Capsule())
        .padding(.horizontal, 20)
    }
}

// MARK: - Selection bar (ThreadListSelectionBar.tsx)

/// resolveBulkThreadActions (client-runtime threadSelection.ts), for the actions this server offers
/// (no archive, no title regeneration): which selected threads each action applies to.
struct MobileBulkPlan: Equatable {
    var count = 0
    var settle: [String] = []
    var unsettle: [String] = []
    var snooze: [String] = []
    var unsnooze: [String] = []
    var pin: [String] = []
    var unpin: [String] = []
    var markUnread: [String] = []
    var delete: [String] = []
    /// [ios-parity2] Fils qu'on peut archiver (pas au travail) et dont on peut recalculer le titre.
    var archive: [String] = []
    var regenerateTitle: [String] = []

    init() {}

    /// Pas d'approbation ni de demande autre qu'une question en attente, pas de tour en file.
    static func canSnooze(_ t: ThreadSummary) -> Bool {
        t.pendingApprovals == 0 && (t.pendingRequestKind == nil || t.pendingRequestKind == "user_input")
            && (t.queuedTurns ?? 0) == 0
    }

    init(_ threads: [ThreadSummary], now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        count = threads.count
        for t in threads {
            if t.settledAtMs != nil { unsettle.append(t.id) } else { settle.append(t.id) }
            let snoozed = (t.snoozedUntilMs ?? 0) > now
            if snoozed { unsnooze.append(t.id) }
            if t.settledAtMs == nil { snooze.append(t.id) }
            if t.pinned == true { unpin.append(t.id) } else { pin.append(t.id) }
            if t.runState.kind == "completed" { markUnread.append(t.id) }
            delete.append(t.id)
            if !t.runState.isWorking && !t.runState.isAwaitingInput { archive.append(t.id) }
            regenerateTitle.append(t.id)
        }
    }

    /// "settle" first, else "unsettle".
    var primaryIsUnsettle: Bool { settle.isEmpty && !unsettle.isEmpty }
    /// Wake replaces Snooze when every selected thread is snoozed.
    var secondaryIsWake: Bool { count > 0 && unsnooze.count == count }

    /// isSubset: "Settle (2)" only when the action covers part of the selection.
    func label(_ verb: String, _ n: Int) -> String { n > 0 && n < count ? "\(verb) (\(n))" : verb }
}

struct MobileThreadSelectionBar: View {
    let plan: MobileBulkPlan
    let allSelected: Bool
    let onAction: (MobileBulkAction) -> Void
    let onSnooze: (MobileSnoozePreset) -> Void
    let onCustomSnooze: () -> Void
    let onToggleAll: () -> Void
    let onCancel: () -> Void

    private var count: Int { plan.count }

    /// ThreadListSelectionBar.tsx: top row (cancel, "N selected", Select all), hairline, then
    /// Settle / Un-settle (primary pill), Snooze / Wake (secondary pill) and More actions.
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onCancel) {
                    Image(systemName: "xmark").font(.scaled(16, weight: .semibold)).frame(width: 40, height: 40)
                }
                .foregroundStyle(MStyle.fg)
                .accessibilityLabel("Cancel selection")
                Text(count == 0 ? "Select threads" : "\(count) selected")
                    .font(.scaled(13, weight: .semibold)).foregroundStyle(MStyle.fg).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.updatesFrequently)
                Button(allSelected ? "Deselect all" : "Select all", action: onToggleAll)
                    .font(.scaled(13, weight: .medium)).foregroundStyle(MStyle.primary)
                    .padding(.horizontal, 10).frame(minHeight: 40)
            }
            Rectangle().fill(MStyle.border).frame(height: 1).padding(.top, 4).padding(.bottom, 10)
            HStack(spacing: 8) {
                let primaryIds = plan.primaryIsUnsettle ? plan.unsettle : plan.settle
                Button { onAction(plan.primaryIsUnsettle ? .unsettle : .settle) } label: {
                    Label(plan.primaryIsUnsettle ? plan.label("Un-settle", plan.unsettle.count) : plan.label("Settle", plan.settle.count),
                          systemImage: plan.primaryIsUnsettle ? "arrow.uturn.backward" : "checkmark")
                        .font(.scaled(13, weight: .medium)).frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(primaryIds.isEmpty ? MStyle.muted : MStyle.onPrimary)
                        .background(primaryIds.isEmpty ? MStyle.border : MStyle.primary, in: Capsule())
                }
                .disabled(primaryIds.isEmpty)
                if plan.secondaryIsWake {
                    Button { onAction(.wake) } label: {
                        pill(plan.label("Wake", plan.unsnooze.count), icon: "clock", enabled: true)
                    }
                } else {
                    Menu { snoozeMenu } label: {
                        pill(plan.label("Snooze", plan.snooze.count), icon: "clock", enabled: !plan.snooze.isEmpty)
                    }
                    .disabled(plan.snooze.isEmpty)
                    .accessibilityLabel(plan.label("Snooze", plan.snooze.count))
                }
                Menu { moreMenu } label: {
                    Image(systemName: "ellipsis").font(.scaled(18, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(count == 0 ? MStyle.muted : MStyle.fg)
                        .background(Circle().fill(MStyle.screen).overlay(Circle().stroke(MStyle.border)))
                }
                .disabled(count == 0)
                .accessibilityLabel("More actions")
            }
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
    }

    private func pill(_ title: String, icon: String, enabled: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.scaled(13, weight: .medium)).frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(enabled ? MStyle.fg : MStyle.muted)
            .background(Capsule().fill(MStyle.screen).overlay(Capsule().stroke(MStyle.border)))
    }

    @ViewBuilder
    private var snoozeMenu: some View {
        ForEach(MobileSnoozePreset.defaults()) { p in
            Button { onSnooze(p) } label: { Text(p.label); Text(p.whenLabel) }
        }
        Button("Custom…", action: onCustomSnooze)
    }

    /// moreMenuActions, same order.
    @ViewBuilder
    private var moreMenu: some View {
        if !plan.primaryIsUnsettle && !plan.unsettle.isEmpty {
            Button { onAction(.unsettle) } label: { Label(plan.label("Un-settle", plan.unsettle.count), systemImage: "arrow.uturn.backward") }
        }
        if !plan.secondaryIsWake && !plan.unsnooze.isEmpty {
            Button { onAction(.wake) } label: { Label(plan.label("Wake", plan.unsnooze.count), systemImage: "clock") }
        }
        if plan.secondaryIsWake && !plan.snooze.isEmpty {
            Menu { snoozeMenu } label: { Label(plan.label("Snooze", plan.snooze.count), systemImage: "clock") }
        }
        if !plan.pin.isEmpty {
            Button { onAction(.pin) } label: { Label(plan.label("Pin", plan.pin.count), systemImage: "pin") }
        }
        if !plan.unpin.isEmpty {
            Button { onAction(.unpin) } label: { Label(plan.label("Unpin", plan.unpin.count), systemImage: "pin.slash") }
        }
        if !plan.regenerateTitle.isEmpty {
            Button { onAction(.regenerateTitles) } label: {
                Label(plan.regenerateTitle.count > 0 && plan.regenerateTitle.count < plan.count
                      ? "Regenerate titles (\(plan.regenerateTitle.count))" : "Regenerate titles", systemImage: "arrow.clockwise")
            }
        }
        if !plan.markUnread.isEmpty {
            Button { onAction(.markUnread) } label: { Label(plan.label("Mark unread", plan.markUnread.count), systemImage: "envelope.badge") }
        }
        if !plan.archive.isEmpty {
            Button { onAction(.archive) } label: {
                Label(plan.archive.count > 0 && plan.archive.count < plan.count ? "Archive (\(plan.archive.count))" : "Archive",
                      systemImage: "archivebox")
            }
        }
        if !plan.delete.isEmpty {
            Button(role: .destructive) { onAction(.delete) } label: { Label(plan.label("Delete", plan.delete.count), systemImage: "trash") }
        }
    }
}

enum MobileBulkAction { case settle, unsettle, wake, pin, unpin, markUnread, delete, archive, regenerateTitles }
