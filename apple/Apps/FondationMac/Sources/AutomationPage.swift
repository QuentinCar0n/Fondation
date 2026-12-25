import AppKit
import FondationKit
import QuickLook
import SwiftUI

/// Tabs of an automation's page (docs/automations/SPEC.md 8.1).
enum AutomationTab: String, CaseIterable {
    case overview, queue, runs, reports, settings

    var title: String {
        switch self {
        case .overview: "Overview"
        case .queue: "Queue"
        case .runs: "Runs"
        case .reports: "Reports"
        case .settings: "Settings"
        }
    }
}

/// Page of an automation in the main column: header with the night pill, then the tabs.
struct AutomationPage: View {
    var automations: AutomationsStore = .shared
    let automationId: String
    @Binding var tab: AutomationTab
    var onClose: () -> Void = {}
    @State private var previewURL: URL?
    @State private var infoNotes = PageInfoNotes()
    @Environment(\.colorScheme) private var scheme

    private var detail: AutomationDetail? { automations.details[automationId] }

    var body: some View {
        VStack(spacing: 0) {
            if let d = detail {
                AutomationPageHeader(automations: automations, detail: d, notes: infoNotes, tab: $tab)
                ScrollView {
                    Group {
                        switch tab {
                        case .overview: AutomationOverviewTab(automations: automations, detail: d, open: openReport)
                        case .queue: AutomationQueueTab(automations: automations, detail: d)
                        case .runs: AutomationRunsTab(automations: automations, detail: d)
                        case .reports: AutomationReportsTab(automations: automations, detail: d, open: openReport)
                        case .settings: AutomationSettingsTab(automations: automations, detail: d, onDeleted: onClose)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .frame(maxWidth: 920, alignment: .topLeading)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
                .pageInfoHost(infoNotes)
            } else {
                // As wide as the page: its background was a dark band behind the loading sign.
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(FondationPalette.contentBg(scheme))
        .quickLookPreview($previewURL)
        .task(id: "\(automationId) \(automations.api?.isConnected ?? false)") { // again when the daemon is back, not 20 s later
            while !Task.isCancelled {
                let d = await automations.loadDetail(automationId)
                if d == nil, automations.available, !automations.automations.contains(where: { $0.id == automationId }) {
                    onClose()
                    return
                }
                // Faster while a night runs.
                try? await Task.sleep(for: .seconds(d?.automation.running == true ? 5 : 20))
            }
        }
    }

    private func openReport(_ item: AutomationRunItem) {
        Task { previewURL = await automations.downloadReport(automationId, item: item) }
    }
}

struct AutomationPageHeader: View {
    var automations: AutomationsStore
    let detail: AutomationDetail
    let notes: PageInfoNotes
    @Binding var tab: AutomationTab
    @Environment(\.colorScheme) private var scheme

    private var a: AutomationSummary { detail.automation }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                AutomationGlyph(glyph: a.glyph, tint: a.tint, size: 34, dimmed: !a.enabled)
                VStack(alignment: .leading, spacing: 3) {
                    Text(a.name).textFont(16, weight: .semibold).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                    HStack(spacing: 5) {
                        Text(scopeText)
                        Text("·").foregroundStyle(FStyle.textDim(scheme))
                        Text("label")
                        Text(a.settings.label)
                            .textFont(11.5, design: .monospaced)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(FStyle.codeBg(scheme)))
                    }
                    .textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                }
                Spacer(minLength: 12)
                AutomationNightPill(text: a.nightPill(), running: a.running)
                if a.running {
                    SSmallButton("Stop", icon: "stop.fill") { Task { await automations.stopNight(a.id) } }
                        .help("Stop the current night after cancelling the agent's turn")
                }
                PageInfoNotesButton(pageTitle: a.name, notes: notes)
            }
            .padding(.top, 10)
            if detail.stopped {
                HStack(spacing: 8) {
                    Image(systemName: "stop.circle.fill").foregroundStyle(FondationPalette.diffRed)
                    Text("All automations are stopped. No night starts until you resume.")
                        .textFont(12.5).foregroundStyle(FStyle.text(scheme))
                    Spacer()
                    SSmallButton("Resume", icon: "play.fill") { Task { await automations.setAllStopped(false) } }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(FondationPalette.diffRed.opacity(0.08)))
            }
            HStack(spacing: 18) {
                ForEach(AutomationTab.allCases, id: \.self) { t in
                    Button { tab = t } label: {
                        HStack(spacing: 5) {
                            Text(t.title)
                            if t == .queue, a.queued > 0 { count(a.queued) }
                            if t == .overview, a.needsReview > 0 { AutomationReviewBadge(a.needsReview).scaleEffect(0.9) }
                        }
                        .textFont(13, weight: t == tab ? .semibold : .medium)
                        .foregroundStyle(t == tab ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                        .padding(.vertical, 8)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(t == tab ? AutomationColors.pink : .clear).frame(height: 2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(t == tab ? .isSelected : [])
                }
                Spacer()
            }
        }
        .padding(.horizontal, 24)
        .overlay(alignment: .bottom) { Rectangle().fill(FStyle.divider(scheme)).frame(height: 1) }
    }

    private func count(_ n: Int) -> some View {
        Text("\(n)").textFont(11, weight: .medium).monospacedDigit().foregroundStyle(FStyle.textMuted(scheme))
    }

    private var scopeText: String {
        switch a.scope {
        case .all: return "All projects"
        case .projects(let ids):
            let names = ids.compactMap { id in detail.projects.first { $0.id == id }?.name }
            if names.isEmpty { return a.scopeLine }
            return names.count <= 2 ? names.joined(separator: ", ") : "\(names[0]) +\(names.count - 1)"
        }
    }
}

// MARK: - Building blocks

struct AutomationSectionHeader: View {
    let title: String
    var count: Int? = nil
    var trailing: String? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 7) {
            Text(title).textFont(13, weight: .semibold).foregroundStyle(FStyle.fg(scheme))
            if let count { Text("\(count)").textFont(13).foregroundStyle(FStyle.textMuted(scheme)) }
            Spacer()
            if let trailing { Text(trailing).textFont(11.5).foregroundStyle(FStyle.textMuted(scheme)) }
        }
        .padding(.bottom, 7)
    }
}

struct AutomationCard<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FStyle.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct AutomationEmptyRow: View {
    let text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(text).textFont(12.5).foregroundStyle(FStyle.textMuted(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 12)
    }
}

/// A small bordered button like the mockup's "PDF" / "PR" / "Retry".
struct AutomationRowButton: View {
    let title: String
    var prominent = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .textFont(11.5, weight: prominent ? .semibold : .medium)
                .foregroundStyle(prominent ? Color.white : FStyle.fg(scheme))
                .padding(.horizontal, 10).frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(prominent ? AutomationColors.pink.opacity(hover ? 0.88 : 1) : FStyle.pill(scheme).opacity(hover ? 1 : 0.8))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(prominent ? Color.clear : FStyle.hairline(scheme), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct AutomationNumber: View {
    let number: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text("#\(number)")
            .textFont(11.5, design: .monospaced)
            .foregroundStyle(FStyle.textMuted(scheme))
            .frame(width: 44, alignment: .leading)
    }
}

/// Wrapping row (the pipeline strip).
struct AutomationFlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > width { x = 0; y += line + lineSpacing; line = 0 }
            x += sz.width + spacing
            maxX = max(maxX, x - spacing)
            line = max(line, sz.height)
        }
        return CGSize(width: min(maxX, width), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { x = bounds.minX; y += line + lineSpacing; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            line = max(line, sz.height)
        }
    }
}

// MARK: - Overview

struct AutomationOverviewTab: View {
    var automations: AutomationsStore
    let detail: AutomationDetail
    let open: (AutomationRunItem) -> Void
    @State private var dragging: String?
    @Environment(\.colorScheme) private var scheme

    private var id: String { detail.automation.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            pipeline
            VStack(alignment: .leading, spacing: 0) {
                AutomationSectionHeader(title: "Needs your review", count: detail.review.count,
                                        trailing: detail.review.isEmpty ? nil : "from last night")
                AutomationCard {
                    if detail.review.isEmpty {
                        AutomationEmptyRow(text: "Nothing to review. Fixed issues show up here in the morning.")
                    }
                    ForEach(Array(detail.review.enumerated()), id: \.element.id) { i, item in
                        if i > 0 { Divider().overlay(FStyle.hairline(scheme)) }
                        AutomationReviewRow(item: item,
                                            openPDF: { open(item) },
                                            openPR: { if let s = item.prUrl, let u = URL(string: s) { NSWorkspace.shared.open(u) } },
                                            retry: { Task { await automations.retry(id, item: item.id) } },
                                            dismiss: { Task { await automations.dismiss(id, item: item.id) } })
                    }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                AutomationSectionHeader(title: "Tonight's queue", count: detail.queue.count,
                                        trailing: detail.queue.count > 1 ? "drag to reorder" : nil)
                AutomationCard {
                    if detail.queue.isEmpty {
                        AutomationEmptyRow(text: "No issue queued. Add the label \(detail.automation.settings.label) to a GitHub issue in a project of this automation.")
                    }
                    ForEach(Array(detail.queue.enumerated()), id: \.element.key) { i, q in
                        if i > 0 { Divider().overlay(FStyle.hairline(scheme)) }
                        AutomationQueueRow(item: q, showProject: detail.automation.scope.projectIds?.count != 1)
                            .opacity(dragging == q.key ? 0.4 : 1)
                            .onDrag {
                                dragging = q.key
                                return NSItemProvider(object: q.key as NSString)
                            }
                            .onDrop(of: [.text], delegate: AutomationQueueDrop(target: q.key, detail: detail, automations: automations, dragging: $dragging))
                    }
                }
            }
            stats
        }
    }

    private var pipeline: some View {
        AutomationFlowLayout {
            ForEach(Array(AutomationPipeline.steps.enumerated()), id: \.offset) { i, step in
                HStack(spacing: 5) {
                    if i > 0 {
                        Image(systemName: "arrow.right").glyphFont(9, weight: .semibold).foregroundStyle(FStyle.textDim(scheme))
                    }
                    HStack(spacing: 6) {
                        Image(systemName: step.symbol).glyphFont(10.5, weight: .medium)
                        Text(step.title).textFont(11.5, weight: .medium)
                    }
                    .foregroundStyle(FStyle.text(scheme))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(FStyle.pill(scheme).opacity(0.75)))
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FStyle.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
    }

    private var stats: some View {
        let s = detail.stats
        return HStack(spacing: 8) {
            tile("Fixed this week", "\(s.fixedThisWeek)")
            tile("Success rate", AutomationFormat.percent(s.successRate))
            tile("Avg time / issue", AutomationFormat.minutes(s.avgMinutes))
            tile("Cost last night", s.costLastNight.map(AutomationFormat.cost) ?? "—")
        }
    }

    private func tile(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(k).textFont(11).foregroundStyle(FStyle.textMuted(scheme))
            Text(v).textFont(17, weight: .semibold).monospacedDigit().foregroundStyle(FStyle.fg(scheme))
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FStyle.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
    }
}

struct AutomationQueueDrop: DropDelegate {
    let target: String
    let detail: AutomationDetail
    var automations: AutomationsStore
    @Binding var dragging: String?

    func performDrop(info: DropInfo) -> Bool {
        defer { dragging = nil }
        guard let from = dragging, from != target else { return false }
        let keys = detail.queue.map(\.key)
        guard let fi = keys.firstIndex(of: from), let ti = keys.firstIndex(of: target) else { return false }
        Task { await automations.reorder(detail.automation.id, from: IndexSet(integer: fi), to: ti > fi ? ti + 1 : ti) }
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
}

struct AutomationReviewRow: View {
    let item: AutomationRunItem
    let openPDF: () -> Void
    let openPR: () -> Void
    let retry: () -> Void
    let dismiss: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 8) {
            AutomationNumber(number: item.number)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).textFont(13, weight: .semibold).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                Text(item.reviewLine).textFont(11.5).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
            }
            Spacer(minLength: 8)
            AutomationStatusTag(item.itemStatus)
            if item.hasReport { AutomationRowButton(title: item.hasPDF ? "PDF" : "Report", action: openPDF) }
            if item.prUrl != nil { AutomationRowButton(title: "PR", prominent: true, action: openPR) }
            if item.itemStatus == .failed || item.itemStatus == .blocked {
                AutomationRowButton(title: "Retry", action: retry).help("Put the issue back in tonight's queue")
            }
            Button(action: dismiss) {
                Image(systemName: "checkmark").glyphFont(10.5, weight: .semibold).frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .foregroundStyle(FStyle.textMuted(scheme))
            .opacity(hover ? 1 : 0.0)
            .help("Mark as reviewed")
            .accessibilityLabel("Mark as reviewed")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(FStyle.fg(scheme).opacity(hover ? 0.025 : 0))
        .onHover { hover = $0 }
        .contextMenu {
            if item.hasReport { Button("Open report", action: openPDF) }
            if item.prUrl != nil { Button("Open pull request", action: openPR) }
            if let u = URL(string: item.url) { Button("Open issue on GitHub") { NSWorkspace.shared.open(u) } }
            Divider()
            Button("Retry tonight", action: retry)
            Button("Mark as reviewed", action: dismiss)
        }
    }
}

struct AutomationQueueRow: View {
    let item: AutomationQueueItem
    var showProject = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").glyphFont(10).foregroundStyle(FStyle.textDim(scheme))
            AutomationNumber(number: item.number)
            Text(item.title).textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
            Spacer(minLength: 8)
            if showProject {
                Text(item.projectName).textFont(11).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
            }
            if item.attempts > 0 {
                Text("\(item.attempts) tried").textFont(11).foregroundStyle(AutomationColors.warn)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .contentShape(Rectangle())
    }
}

// MARK: - Queue

struct AutomationQueueTab: View {
    var automations: AutomationsStore
    let detail: AutomationDetail
    @State private var refreshing = false
    @Environment(\.colorScheme) private var scheme

    private var id: String { detail.automation.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Open issues labeled \(detail.automation.settings.label) in \(detail.automation.scopeLine.lowercased()), in passing order.")
                    .textFont(12.5).foregroundStyle(FStyle.textMuted(scheme))
                Spacer()
                SSmallButton(refreshing ? "Refreshing…" : "Refresh from GitHub", icon: "arrow.clockwise") {
                    refreshing = true
                    Task { await automations.refreshQueue(id); refreshing = false }
                }
                .disabled(refreshing)
            }
            AutomationCard {
                if detail.queue.isEmpty { AutomationEmptyRow(text: "The queue is empty.") }
                ForEach(Array(detail.queue.enumerated()), id: \.element.key) { i, q in
                    if i > 0 { Divider().overlay(FStyle.hairline(scheme)) }
                    HStack(spacing: 0) {
                        AutomationQueueRow(item: q)
                        Menu {
                            if i > 0 { Button("Move to top") { Task { await automations.moveToFront(id, key: q.key) } } }
                            if let u = URL(string: q.url) { Button("Open on GitHub") { NSWorkspace.shared.open(u) } }
                            Divider()
                            Button("Remove from queue", role: .destructive) { Task { await automations.remove(id, key: q.key) } }
                        } label: {
                            Image(systemName: "ellipsis").glyphFont(12).frame(width: 26, height: 26)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("More actions")
                        .accessibilityLabel("More actions")
                        .padding(.trailing, 8)
                    }
                }
            }
            PageNote("Queue", "A removed issue stays out until you requeue it from a run. An issue that loses its label leaves the queue at the next refresh.")
                .textFont(11.5).foregroundStyle(FStyle.textDim(scheme))
        }
    }
}

// MARK: - Runs

struct AutomationRunsTab: View {
    var automations: AutomationsStore
    let detail: AutomationDetail
    @State private var expanded: String?
    @State private var items: [String: [AutomationRunItem]] = [:]
    @Environment(\.colorScheme) private var scheme

    private var id: String { detail.automation.id }

    var body: some View {
        let rows = automations.runs[id] ?? []
        AutomationCard {
            if rows.isEmpty { AutomationEmptyRow(text: "No night yet. The first one starts at \(detail.automation.trigger.timeOfDay).") }
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                if i > 0 { Divider().overlay(FStyle.hairline(scheme)) }
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        expanded = expanded == row.id ? nil : row.id
                        if expanded == row.id, items[row.id] == nil {
                            Task {
                                let list = await automations.runItems(id, run: row.id)
                                if !list.isEmpty { items[row.id] = list }
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: expanded == row.id ? "chevron.down" : "chevron.right")
                                .glyphFont(9.5, weight: .semibold).foregroundStyle(FStyle.textMuted(scheme)).frame(width: 10)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(date(row.run.startedAt) + (row.run.manual ? " · Run now" : ""))
                                    .textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                                Text("\(row.digest.fixed) fixed · \(row.digest.failed) failed · \(row.digest.blocked) blocked · \(row.run.stopReasonLabel)")
                                    .textFont(11.5).foregroundStyle(FStyle.textMuted(scheme))
                            }
                            Spacer()
                            if row.run.isRunning { ProgressView().controlSize(.small) }
                            Text(AutomationFormat.cost(row.run.spentUsd))
                                .textFont(12, weight: .medium).monospacedDigit().foregroundStyle(FStyle.text(scheme))
                        }
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if expanded == row.id {
                        ForEach(itemsFor(row.id)) { it in
                            HStack(spacing: 8) {
                                AutomationNumber(number: it.number)
                                Button(it.title) { NotificationCenter.default.post(name: ScheduledSettingsPage.openThreadNotification, object: it.threadId) }
                                    .buttonStyle(.plain).disabled(it.threadId == nil).accessibilityHint("Opens its chat")
                                    .textFont(12.5).foregroundStyle(FStyle.text(scheme)).lineLimit(1)
                                Spacer()
                                Text(AutomationFormat.duration(ms: it.durationMs)).textFont(11).foregroundStyle(FStyle.textMuted(scheme))
                                AutomationStatusTag(it.itemStatus)
                                if it.itemStatus != .fixed {
                                    AutomationRowButton(title: "Requeue") { Task { await automations.requeue(id, key: "\(it.projectId):\(it.number)") } }
                                }
                            }
                            .padding(.leading, 34).padding(.trailing, 12).padding(.vertical, 6)
                            .help(it.log)
                        }
                        .padding(.bottom, 6)
                    }
                }
            }
        }
        .task(id: id) {
            if expanded == nil { expanded = detail.lastRun?.id }
            await automations.loadRuns(id)
            if let run = expanded, items[run] == nil, automations.api != nil {
                let list = await automations.runItems(id, run: run)
                if !list.isEmpty { items[run] = list }
            }
        }
    }

    /// The last night's items come with the detail, which stays up to date while the night runs.
    private func itemsFor(_ run: String) -> [AutomationRunItem] {
        detail.lastRun?.id == run ? detail.lastRunItems : items[run] ?? []
    }

    private func date(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM · HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }
}

// MARK: - Reports

struct AutomationReportsTab: View {
    var automations: AutomationsStore
    let detail: AutomationDetail
    let open: (AutomationRunItem) -> Void
    @Environment(\.colorScheme) private var scheme

    private var id: String { detail.automation.id }

    var body: some View {
        let list = automations.reports[id] ?? []
        AutomationCard {
            if list.isEmpty { AutomationEmptyRow(text: "No report yet. Every issue the night works on gets a one-page PDF.") }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, item in
                if i > 0 { Divider().overlay(FStyle.hairline(scheme)) }
                Button { open(item) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.hasPDF ? "doc.richtext" : "doc.text")
                            .glyphFont(15).foregroundStyle(AutomationColors.pink).frame(width: 22)
                        AutomationNumber(number: item.number)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                            Text("\(item.projectName) · \(AutomationFormat.duration(ms: item.durationMs)) · \(AutomationFormat.cost(item.costUsd))")
                                .textFont(11.5).foregroundStyle(FStyle.textMuted(scheme))
                        }
                        Spacer()
                        AutomationStatusTag(item.itemStatus)
                        Image(systemName: "eye").glyphFont(11).foregroundStyle(FStyle.textMuted(scheme))
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open in Quick Look")
            }
        }
        .task(id: id) { await automations.loadReports(id) }
    }
}

// MARK: - Settings

struct AutomationSettingsTab: View {
    var automations: AutomationsStore
    let detail: AutomationDetail
    var onDeleted: () -> Void
    @State private var name = ""
    @State private var label = ""
    @State private var start = "01:00"
    @State private var end = "06:00"
    @State private var weekdays: Set<Int> = []
    @State private var budget = 10.0
    @State private var provider = ""
    @State private var tries = 2
    @State private var draft = true
    @State private var allProjects = true
    @State private var chosen: Set<String> = []
    @State private var message: String?
    @State private var confirmDelete = false
    @State private var loaded = false
    /// Fields as last loaded or saved: edits not saved yet survive a change made elsewhere.
    @State private var loadedFields = ""
    @Environment(\.colorScheme) private var scheme

    private var a: AutomationSummary { detail.automation }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            group("General") {
                row("Name") { TextField("Name", text: $name).textFieldStyle(.roundedBorder).frame(width: 260) }
                row("On") {
                    Toggle("", isOn: Binding(get: { a.enabled }, set: { v in Task { await save(["enabled": v]) } }))
                        .toggleStyle(.switch).labelsHidden()
                }
            }
            group("Issues") {
                row("Label") {
                    TextField("fondation:auto", text: $label).textFieldStyle(.roundedBorder).frame(width: 200)
                        .textFont(12.5, design: .monospaced)
                }
                row("Projects") {
                    FSegmentedPicker("Projects", selection: $allProjects, width: 260) {
                        Text("All projects").tag(true)
                        Text("Selected projects").tag(false)
                    }
                }
                if !allProjects {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(detail.projects) { p in
                            Toggle(isOn: Binding(get: { chosen.contains(p.id) }, set: { on in
                                if on { chosen.insert(p.id) } else { chosen.remove(p.id) }
                            })) {
                                HStack(spacing: 6) {
                                    Text(p.name).textFont(12.5)
                                    if let r = p.repo { Text(r).textFont(11.5).foregroundStyle(FStyle.textMuted(scheme)) }
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .padding(.leading, 140)
                }
            }
            group("Night") {
                row("Window") {
                    HStack(spacing: 6) {
                        TextField("01:00", text: $start).textFieldStyle(.roundedBorder).frame(width: 64)
                        Text("to").foregroundStyle(FStyle.textMuted(scheme))
                        TextField("06:00", text: $end).textFieldStyle(.roundedBorder).frame(width: 64)
                        Text("local time").textFont(11.5).foregroundStyle(FStyle.textMuted(scheme))
                    }
                }
                row("Days") {
                    HStack(spacing: 4) {
                        ForEach(Array(["S", "M", "T", "W", "T", "F", "S"].enumerated()), id: \.offset) { i, d in
                            Button {
                                if weekdays.contains(i) { weekdays.remove(i) } else { weekdays.insert(i) }
                            } label: {
                                Text(d).glyphFont(11.5, weight: .semibold)
                                    .frame(width: 24, height: 24)
                                    .foregroundStyle(weekdays.contains(i) ? Color.white : FStyle.text(scheme))
                                    .background(Circle().fill(weekdays.contains(i) ? AutomationColors.pink : FStyle.pill(scheme)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                row("Budget") {
                    HStack(spacing: 6) {
                        TextField("10", value: $budget, format: .number.precision(.fractionLength(0...2)))
                            .textFieldStyle(.roundedBorder).frame(width: 70)
                        Text("USD per night · no new issue starts once reached")
                            .textFont(11.5).foregroundStyle(FStyle.textMuted(scheme))
                    }
                }
            }
            group("Agent") {
                row("Engine") {
                    TextField("Project default", text: $provider).textFieldStyle(.roundedBorder).frame(width: 200)
                }
                row("Tries per issue") {
                    Stepper("\(tries)", value: $tries, in: 1...5).frame(width: 90)
                }
                row("Draft pull request") {
                    Toggle("", isOn: $draft).toggleStyle(.switch).labelsHidden()
                }
                PageNote("Agent", "The agent never merges. It works in a fresh worktree of the project and opens a pull request only when its tests pass.")
                    .textFont(11.5).foregroundStyle(FStyle.textDim(scheme))
            }
            HStack(spacing: 8) {
                SSmallButton("Save", icon: "checkmark", prominent: true) { Task { await saveAll() } }
                SSmallButton("Run now", icon: "play") {
                    Task { message = await automations.runNow(a.id)?.message ?? "Started. Follow it in the Runs tab." }
                }
                .disabled(a.running)
                .help("Start a night now, outside the window (for testing)")
                if let message { Text(message).textFont(12).foregroundStyle(FStyle.textMuted(scheme)) }
                Spacer()
                SSmallButton("Stop all automations", icon: "stop") { Task { await automations.setAllStopped(true) } }
                SSmallButton("Delete", destructive: true) { confirmDelete = true }
            }
        }
        .onAppear(perform: load)
        // The On switch or another device changes the automation: reload, but never over edits
        // not saved yet (UI audit Mac #8).
        .onChange(of: a.updatedAt) { _, _ in if fields == loadedFields { load() } }
        .confirmationDialog("Delete “\(a.name)”?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                Task { if await automations.delete(a.id) == nil { onDeleted() } }
            }
        } message: {
            Text("Its queue, runs and reports are deleted. Pull requests already opened stay on GitHub.")
        }
    }

    private func load() {
        name = a.name; label = a.settings.label
        start = a.trigger.timeOfDay; end = a.trigger.endTime; weekdays = Set(a.trigger.weekdays)
        budget = a.settings.budgetUsd; provider = a.settings.provider ?? ""; tries = a.settings.maxTries; draft = a.settings.draftPr
        allProjects = a.scope == .all; chosen = Set(a.scope.projectIds ?? [])
        loaded = true
        loadedFields = fields
    }

    /// The editable fields, as one comparable value.
    private var fields: String {
        "\(name)|\(label)|\(start)|\(end)|\(weekdays.sorted())|\(budget)|\(provider)|\(tries)|\(draft)|\(allProjects)|\(chosen.sorted())"
    }

    private func save(_ patch: [String: Any]) async {
        message = await automations.update(a.id, patch: patch)?.message
    }

    private func saveAll() async {
        var patch: [String: Any] = [
            "name": name,
            "trigger": ["timeOfDay": start, "endTime": end, "weekdays": weekdays.sorted()],
            "settings": ["label": label, "budget_usd": budget, "max_tries": tries, "draft_pr": draft,
                         "provider": provider.isEmpty ? NSNull() : provider] as [String: Any],
        ]
        let scope: AutomationScope = allProjects ? .all : .projects(chosen.sorted())
        if let data = try? JSONEncoder().encode(scope), let s = try? JSONSerialization.jsonObject(with: data) { patch["scope"] = s }
        if let e = await automations.update(a.id, patch: patch) { message = e.message } else { message = "Saved."; loadedFields = fields }
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).textFont(12, weight: .semibold).foregroundStyle(FStyle.textMuted(scheme))
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FStyle.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
    }

    private func row<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 12) {
            Text(title).textFont(12.5).foregroundStyle(FStyle.text(scheme)).frame(width: 128, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }
}
