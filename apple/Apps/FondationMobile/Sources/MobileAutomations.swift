import FondationKit
import QuickLook
import SwiftUI

// [automations] iPhone and iPad (docs/automations/SPEC.md 8.2): the entry in the Chats list (iPhone
// row, iPad sidebar section above Bots), the list of automations, an automation's page as an
// inset-grouped list (review with Quick Look PDF, queue with swipe to retry/remove, runs, settings)
// and the template gallery. Same data and behavior as the Mac (AutomationPage.swift).

// MARK: - Entry

struct MobileAutomationsEntry: View {
    @Bindable var store: FondationStoreViewModel
    let sidebar: Bool
    var automations: AutomationsStore = .shared
    @State private var selection = MobileAutomationsSelection.shared

    var body: some View {
        VStack(spacing: 0) { // not a Group: an empty one never runs its .task
            if automations.available {
                if sidebar { sidebarSection } else { phoneRow }
            }
        }
        .listRowInsets(EdgeInsets()).listRowBackground(MStyle.screen).listRowSeparator(.hidden)
        .task(id: store.baseURL) {
            if automations.api !== store { automations.api = store }
            while !Task.isCancelled {
                await automations.load()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private var summary: String {
        if automations.stopped { return "All stopped" }
        let list = automations.automations
        if let running = list.first(where: { $0.running }) { return "\(running.name) · running now" }
        if let next = list.first(where: { $0.enabled }) { return next.nightPill() }
        return list.isEmpty ? "Fix tagged issues at night" : "All off"
    }

    private var phoneRow: some View {
        Button { MobileScreens.push(.automations) } label: {
            HStack(spacing: 12) {
                AutomationGlyph(glyph: automations.automations.first?.glyph ?? "🌙",
                                tint: automations.automations.first?.tint ?? ["#1e3a8a", "#7c3aed"], size: 30)
                    .frame(width: 44, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Automations").textFont(16, weight: .semibold).foregroundStyle(MStyle.fg)
                    Text(summary).textFont(13)
                        .foregroundStyle(automations.stopped ? FondationPalette.diffRed : MStyle.muted).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if automations.needsReviewTotal > 0 { AutomationReviewBadge(automations.needsReviewTotal) }
                Image(systemName: "chevron.right").glyphFont(14, weight: .semibold).foregroundStyle(MStyle.chevron)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(MobileRowPressStyle())
        .padding(.horizontal, 16).padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Automations, \(summary)" + (automations.needsReviewTotal > 0 ? ", \(automations.needsReviewTotal) to review" : ""))
        .accessibilityAddTraits(.isButton)
    }

    private var sidebarSection: some View {
        VStack(spacing: 0) {
            Button { MobileScreens.replaceRoot(.automations) } label: {
                HStack(spacing: 6) {
                    Text("Automations").textFont(13, weight: .medium)
                    Spacer()
                    if automations.stopped {
                        Text("All stopped").textFont(12, weight: .medium).foregroundStyle(FondationPalette.diffRed)
                    }
                    Image(systemName: "chevron.right").glyphFont(11, weight: .semibold).foregroundStyle(MStyle.chevron)
                }
                .foregroundStyle(MStyle.muted)
                .padding(.horizontal, 20).frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the list of automations")
            ForEach(automations.automations) { a in
                let active = selection.activeId == a.id
                Button { MobileScreens.replaceRoot(.automation(id: a.id)) } label: {
                    HStack(spacing: 10) {
                        AutomationGlyph(glyph: a.glyph, tint: a.tint, size: 22, dimmed: !a.enabled)
                        Text(a.name).textFont(15, weight: active ? .semibold : .regular)
                            .foregroundStyle(a.enabled ? MStyle.fg : MStyle.muted).lineLimit(1)
                        Spacer(minLength: 4)
                        if a.needsReview > 0 { AutomationReviewBadge(a.needsReview) }
                        else if a.running { ProgressView().controlSize(.mini) }
                    }
                    .padding(.horizontal, 12).frame(minHeight: 40)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(active ? MStyle.fg.opacity(0.08) : .clear))
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MobileRowPressStyle())
                .accessibilityLabel("\(a.name), \(a.nightPill())")
                .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(.top, 4).padding(.bottom, 4)
    }
}

/// Automation whose page is shown, for the highlight of the iPad sidebar row.
@MainActor
@Observable
final class MobileAutomationsSelection {
    static let shared = MobileAutomationsSelection()
    var activeId: String?
}

// MARK: - List

struct MobileAutomationsList: View {
    @Bindable var store: FondationStoreViewModel
    var automations: AutomationsStore = .shared
    @State private var showGallery = false

    /// Loaded, and nothing in it: the empty state holds the one "New automation" of the screen.
    private var showsEmpty: Bool {
        automations.available && automations.lastError == nil && automations.automations.isEmpty
    }

    @ViewBuilder private var emptyContent: some View {
        if let error = automations.lastError {
            FEmptyState("Couldn't load automations", systemImage: "exclamationmark.triangle", message: error,
                        action: ("Try again", { Task { _ = await automations.load() } }))
        } else if !automations.available {
            FEmptyState("Loading automations", systemImage: "moon.stars", working: true)
        } else {
            FEmptyState("No automations yet", systemImage: "moon.stars", message: "An automation fixes labeled issues while you sleep.",
                        prominent: true, action: ("New automation", { showGallery = true }))
        }
    }

    var body: some View {
        List {
            if automations.stopped {
                Section {
                    Button { Task { await automations.setAllStopped(false) } } label: {
                        Label("Resume all automations", systemImage: "play.fill").foregroundStyle(MStyle.fg)
                    }
                } footer: { Text("No night starts while automations are stopped.") }
                    .listRowBackground(MStyle.groupedCard)
            }
            if automations.automations.isEmpty {
                Section { emptyContent.listRowBackground(Color.clear).listRowSeparator(.hidden) }
            } else {
                Section {
                    ForEach(automations.automations) { a in
                        Button { MobileScreens.push(.automation(id: a.id)) } label: { MobileAutomationRow(automation: a) }
                            .buttonStyle(MobileRowPressStyle())
                    }
                }
                .listRowBackground(MStyle.groupedCard)
                Section {
                    Button { showGallery = true } label: { Label("New automation", systemImage: "plus") }
                    if !automations.stopped {
                        Button(role: .destructive) { Task { await automations.setAllStopped(true) } } label: {
                            Label("Stop all automations", systemImage: "stop.fill")
                        }
                    }
                }
                .listRowBackground(MStyle.groupedCard)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MStyle.screen.ignoresSafeArea())
        .pageInfoNote("", "Let the night shift fix bugs: an automation picks labeled issues and fixes them while you sleep.")
        .msPageInfo()
        .mobileConnectionStatus(store) // the list stays through a cut, and "Loading automations" says what it waits for (issue #8)
        .navigationTitle("Automations")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !showsEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showGallery = true } label: { Image(systemName: "plus").foregroundStyle(MStyle.fg) }
                        .accessibilityLabel("New automation")
                }
            }
        }
        .refreshable { await automations.load() }
        .task(id: store.isConnected) { // again when the Mac is back: a page opened during a cut has nothing yet
            if automations.api == nil { automations.api = store }
            await automations.load()
        }
        .sheet(isPresented: $showGallery) {
            MobileAutomationGallery(automations: automations) { created in
                showGallery = false
                if let created {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        MobileScreens.push(.automation(id: created.id))
                    }
                }
            }
        }
    }
}

struct MobileAutomationRow: View {
    let automation: AutomationSummary

    var body: some View {
        HStack(spacing: 12) {
            AutomationGlyph(glyph: automation.glyph, tint: automation.tint, size: 34, dimmed: !automation.enabled)
            VStack(alignment: .leading, spacing: 2) {
                Text(automation.name).textFont(16, weight: .semibold).foregroundStyle(MStyle.fg).lineLimit(1)
                Text(automation.nightPill()).textFont(13).foregroundStyle(MStyle.muted).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if automation.needsReview > 0 { AutomationReviewBadge(automation.needsReview) }
            Image(systemName: "chevron.right").glyphFont(13, weight: .semibold).foregroundStyle(MStyle.chevron)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(automation.name), \(automation.nightPill())")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Page

enum MobileAutomationSegment: String, CaseIterable {
    case overview = "Overview", runs = "Runs", settings = "Settings"
}

struct MobileAutomationPage: View {
    @Bindable var store: FondationStoreViewModel
    let automationId: String
    var automations: AutomationsStore = .shared
    @State private var segment: MobileAutomationSegment = .overview
    @State private var previewURL: URL?
    @State private var opening: String?
    @Environment(\.dismiss) private var dismiss

    private var detail: AutomationDetail? { automations.details[automationId] }

    var body: some View {
        List {
            if let d = detail {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            AutomationGlyph(glyph: d.automation.glyph, tint: d.automation.tint, size: 40, dimmed: !d.automation.enabled)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.automation.scopeLine).textFont(13).foregroundStyle(MStyle.muted)
                                Text("label \(d.automation.settings.label)").textFont(13, design: .monospaced).foregroundStyle(MStyle.muted)
                            }
                        }
                        AutomationNightPill(text: d.automation.nightPill(), running: d.automation.running)
                        Picker("", selection: $segment) {
                            ForEach(MobileAutomationSegment.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.vertical, 4)
                }
                .listRowBackground(MStyle.screen)
                switch segment {
                case .overview: overview(d)
                case .runs: MobileAutomationRunsSections(automations: automations, detail: d, open: open)
                case .settings: MobileAutomationSettingsSections(automations: automations, detail: d) { dismiss() }
                }
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(MStyle.screen)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MStyle.screen.ignoresSafeArea())
        .mobileConnectionStatus(store)
        .navigationTitle(detail?.automation.name ?? "Automation")
        .navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($previewURL)
        .refreshable { await automations.loadDetail(automationId) }
        .onAppear { MobileAutomationsSelection.shared.activeId = automationId }
        .onDisappear { if MobileAutomationsSelection.shared.activeId == automationId { MobileAutomationsSelection.shared.activeId = nil } }
        .task(id: "\(automationId) \(store.isConnected)") { // again when the Mac is back, not 20 s later
            if automations.api == nil { automations.api = store }
            while !Task.isCancelled {
                let d = await automations.loadDetail(automationId)
                try? await Task.sleep(for: .seconds(d?.automation.running == true ? 5 : 20))
            }
        }
    }

    private func open(_ item: AutomationRunItem) {
        opening = item.id
        Task {
            previewURL = await automations.downloadReport(automationId, item: item)
            opening = nil
        }
    }

    @ViewBuilder
    private func overview(_ d: AutomationDetail) -> some View {
        Section {
            if d.review.isEmpty {
                Text("Nothing to review. Fixed issues show up here in the morning.").foregroundStyle(MStyle.muted)
            }
            ForEach(d.review) { item in
                Button { open(item) } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("#\(item.number) \(item.title)").textFont(15, weight: .semibold).foregroundStyle(MStyle.fg).lineLimit(2)
                            Text(item.reviewLine).textFont(13).foregroundStyle(MStyle.muted).lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        if opening == item.id { ProgressView().controlSize(.small) } else { AutomationStatusTag(item.itemStatus) }
                    }
                }
                .disabled(!item.hasReport)
                .swipeActions(edge: .trailing) {
                    Button { Task { await automations.dismiss(automationId, item: item.id) } } label: { Label("Reviewed", systemImage: "checkmark") }
                        .tint(.gray)
                    if item.itemStatus != .fixed {
                        Button { Task { await automations.retry(automationId, item: item.id) } } label: { Label("Retry", systemImage: "arrow.clockwise") }
                            .tint(AutomationColors.pink)
                    }
                }
                .swipeActions(edge: .leading) {
                    if let s = item.prUrl, let u = URL(string: s) {
                        Link(destination: u) { Label("PR", systemImage: "arrow.triangle.pull") }.tint(AutomationColors.pink)
                    }
                }
                .contextMenu {
                    if item.hasReport { Button("Open report") { open(item) } }
                    if let s = item.prUrl, let u = URL(string: s) { Link("Open pull request", destination: u) }
                    if let u = URL(string: item.url) { Link("Open issue on GitHub", destination: u) }
                }
            }
        } header: {
            Text("Needs your review · \(d.review.count)")
        } footer: {
            if !d.review.isEmpty { Text("Tap to read the PDF report. Swipe to retry or mark as reviewed.") }
        }
        .listRowBackground(MStyle.groupedCard)

        Section {
            if d.queue.isEmpty {
                Text("No issue queued. Add the label \(d.automation.settings.label) to a GitHub issue.").foregroundStyle(MStyle.muted)
            }
            ForEach(Array(d.queue.enumerated()), id: \.element.key) { i, q in
                HStack(spacing: 10) {
                    Text("#\(q.number)").textFont(13, design: .monospaced).foregroundStyle(MStyle.muted)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(q.title).textFont(15).foregroundStyle(MStyle.fg).lineLimit(2)
                        Text(q.projectName + (q.attempts > 0 ? " · \(q.attempts) tried" : "")).textFont(12).foregroundStyle(MStyle.muted)
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) { Task { await automations.remove(automationId, key: q.key) } } label: { Label("Remove", systemImage: "trash") }
                }
                .swipeActions(edge: .leading) {
                    if i > 0 {
                        Button { Task { await automations.moveToFront(automationId, key: q.key) } } label: { Label("Top", systemImage: "arrow.up.to.line") }
                            .tint(AutomationColors.pink)
                    }
                }
            }
            .onMove { from, to in Task { await automations.reorder(automationId, from: from, to: to) } }
        } header: {
            Text("Tonight's queue · \(d.queue.count)")
        } footer: {
            if d.queue.count > 1 { Text("Long press and drag to reorder. Swipe to remove or move to the top.") }
        }
        .listRowBackground(MStyle.groupedCard)

        Section("Stats") {
            stat("Fixed this week", "\(d.stats.fixedThisWeek)")
            stat("Success rate", AutomationFormat.percent(d.stats.successRate))
            stat("Avg time / issue", AutomationFormat.minutes(d.stats.avgMinutes))
            stat("Cost last night", d.stats.costLastNight.map(AutomationFormat.cost) ?? "None")
        }
        .listRowBackground(MStyle.groupedCard)
    }

    private func stat(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(MStyle.fg)
            Spacer()
            Text(v).font(.body.monospacedDigit()).foregroundStyle(MStyle.muted)
        }
    }
}

struct MobileAutomationRunsSections: View {
    var automations: AutomationsStore
    let detail: AutomationDetail
    let open: (AutomationRunItem) -> Void

    private var id: String { detail.automation.id }

    var body: some View {
        Group {
            Section("Nights") {
                let rows = automations.runs[id] ?? []
                if rows.isEmpty { Text("No night yet.").foregroundStyle(MStyle.muted) }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(Self.date(row.run.startedAt) + (row.run.manual ? " · Run now" : "")).foregroundStyle(MStyle.fg)
                            Spacer()
                            if row.run.isRunning { ProgressView().controlSize(.small) }
                            Text(AutomationFormat.cost(row.run.spentUsd)).font(.body.monospacedDigit()).foregroundStyle(MStyle.muted)
                        }
                        Text("\(row.digest.fixed) fixed · \(row.digest.failed) failed · \(row.digest.blocked) blocked · \(row.run.stopReasonLabel)")
                            .textFont(13).foregroundStyle(MStyle.muted)
                    }
                }
            }
            .listRowBackground(MStyle.groupedCard)
            Section("Reports") {
                let list = automations.reports[id] ?? []
                if list.isEmpty { Text("No report yet.").foregroundStyle(MStyle.muted) }
                ForEach(list) { item in
                    Button { open(item) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.hasPDF ? "doc.richtext" : "doc.text").foregroundStyle(AutomationColors.pink)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("#\(item.number) \(item.title)").foregroundStyle(MStyle.fg).lineLimit(1)
                                Text("\(item.projectName) · \(AutomationFormat.duration(ms: item.durationMs)) · \(AutomationFormat.cost(item.costUsd))")
                                    .textFont(12).foregroundStyle(MStyle.muted)
                            }
                            Spacer()
                            AutomationStatusTag(item.itemStatus)
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        if item.itemStatus != .fixed {
                            Button { Task { await automations.requeue(id, key: "\(item.projectId):\(item.number)") } } label: {
                                Label("Retry", systemImage: "arrow.clockwise")
                            }
                            .tint(AutomationColors.pink)
                        }
                    }
                }
            }
            .listRowBackground(MStyle.groupedCard)
        }
        .task(id: id) {
            await automations.loadRuns(id)
            await automations.loadReports(id)
        }
    }

    static func date(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM · HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }
}

struct MobileAutomationSettingsSections: View {
    var automations: AutomationsStore
    let detail: AutomationDetail
    var onDeleted: () -> Void
    @State private var name = ""
    @State private var label = ""
    @State private var start = Date()
    @State private var end = Date()
    @State private var budget = 10.0
    @State private var tries = 2
    @State private var draft = true
    @State private var allProjects = true
    @State private var chosen: Set<String> = []
    @State private var message: String?
    @State private var confirmDelete = false

    private var a: AutomationSummary { detail.automation }

    var body: some View {
        Group {
            Section("General") {
                TextField("Name", text: $name)
                Toggle("On", isOn: Binding(get: { a.enabled }, set: { v in Task { message = await automations.update(a.id, patch: ["enabled": v])?.message } }))
                    .tint(AutomationColors.pink)
            }
            .listRowBackground(MStyle.groupedCard)
            Section {
                TextField("fondation:auto", text: $label).font(.body.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("All projects", isOn: $allProjects).tint(AutomationColors.pink)
                if !allProjects {
                    ForEach(detail.projects) { p in
                        Button {
                            if chosen.contains(p.id) { chosen.remove(p.id) } else { chosen.insert(p.id) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(p.name).foregroundStyle(MStyle.fg)
                                    if let r = p.repo { Text(r).textFont(12).foregroundStyle(MStyle.muted) }
                                }
                                Spacer()
                                if chosen.contains(p.id) { Image(systemName: "checkmark").foregroundStyle(AutomationColors.pink) }
                            }
                        }
                    }
                }
            } header: { Text("Issues") } footer: { Text("Only open GitHub issues with this label are picked.") }
                .listRowBackground(MStyle.groupedCard)
            Section("Night") {
                DatePicker("Starts", selection: $start, displayedComponents: .hourAndMinute)
                DatePicker("Ends", selection: $end, displayedComponents: .hourAndMinute)
                HStack {
                    Text("Budget (USD)")
                    Spacer()
                    TextField("10", value: $budget, format: .number).keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 80)
                }
                Stepper("Tries per issue: \(tries)", value: $tries, in: 1...5)
                Toggle("Draft pull request", isOn: $draft).tint(AutomationColors.pink)
            }
            .listRowBackground(MStyle.groupedCard)
            Section {
                Button("Save") { Task { await save() } }.fontWeight(.semibold)
                Button("Run now") { Task { message = await automations.runNow(a.id)?.message ?? "Started." } }.disabled(a.running)
                if a.running { Button("Stop this night") { Task { await automations.stopNight(a.id) } } }
                Button(detail.stopped ? "Resume all automations" : "Stop all automations") {
                    Task { await automations.setAllStopped(!detail.stopped) }
                }
                Button("Delete automation", role: .destructive) { confirmDelete = true }
            } footer: {
                Text(message ?? "Never merges. A draft pull request opens only when the agent's tests pass.")
            }
            .listRowBackground(MStyle.groupedCard)
        }
        .onAppear(perform: load)
        .onChange(of: a.updatedAt) { _, _ in load() }
        .confirmationDialog("Delete “\(a.name)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { if await automations.delete(a.id) == nil { onDeleted() } } }
        } message: {
            Text("Its queue, runs and reports are deleted. Pull requests already opened stay on GitHub.")
        }
    }

    private func load() {
        name = a.name; label = a.settings.label; budget = a.settings.budgetUsd; tries = a.settings.maxTries; draft = a.settings.draftPr
        start = Self.date(a.trigger.timeOfDay); end = Self.date(a.trigger.endTime)
        allProjects = a.scope == .all; chosen = Set(a.scope.projectIds ?? [])
    }

    private func save() async {
        var patch: [String: Any] = [
            "name": name,
            "trigger": ["timeOfDay": Self.hm(start), "endTime": Self.hm(end)],
            "settings": ["label": label, "budget_usd": budget, "max_tries": tries, "draft_pr": draft],
        ]
        let scope: AutomationScope = allProjects ? .all : .projects(chosen.sorted())
        if let data = try? JSONEncoder().encode(scope), let s = try? JSONSerialization.jsonObject(with: data) { patch["scope"] = s }
        message = await automations.update(a.id, patch: patch)?.message ?? "Saved."
    }

    static func date(_ hm: String) -> Date {
        let p = hm.split(separator: ":").compactMap { Int($0) }
        return Calendar.current.date(bySettingHour: p.first ?? 1, minute: p.count > 1 ? p[1] : 0, second: 0, of: Date()) ?? Date()
    }

    static func hm(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

// MARK: - Gallery

struct MobileAutomationGallery: View {
    var automations: AutomationsStore
    let onDone: (AutomationSummary?) -> Void
    @State private var creating = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(automations.templates) { t in
                        Button { create(t) } label: {
                            HStack(spacing: 12) {
                                AutomationGlyph(glyph: t.glyph, tint: t.tint, size: 34, dimmed: !t.available)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(t.name).textFont(16, weight: .semibold).foregroundStyle(t.available ? MStyle.fg : MStyle.muted)
                                        if !t.available {
                                            Text("Coming soon").textFont(11, weight: .medium).foregroundStyle(MStyle.muted)
                                                .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(MStyle.fg.opacity(0.08)))
                                        }
                                    }
                                    Text(t.summary).textFont(13).foregroundStyle(MStyle.muted).lineLimit(3)
                                    Text(t.meta).textFont(12).foregroundStyle(MStyle.muted.opacity(0.8))
                                }
                                Spacer(minLength: 0)
                                if creating && t.available { ProgressView() }
                            }
                        }
                        .disabled(!t.available || creating)
                    }
                } footer: {
                    Text(error ?? "Trigger, steps and output are filled in; everything stays editable.")
                }
                .listRowBackground(MStyle.groupedCard)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(MStyle.screen.ignoresSafeArea())
            .navigationTitle("New automation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { onDone(nil) } }
            }
            .task { await automations.loadTemplates() }
        }
    }

    private func create(_ t: AutomationTemplateInfo) {
        creating = true
        Task {
            let result = await automations.create(template: t.id)
            creating = false
            switch result {
            case .success(let a): onDone(a)
            case .failure(let e): error = e.message
            }
        }
    }
}
