import SwiftUI
import FondationKit

// [ios-misc] Archived threads, copie de ArchivedThreadsScreen.tsx :
// groupes par projet (favicon + titre en capitales + environnement), ligne carte 34 pt
// "archivebox.fill", titre gras + temps relatif, sous-titre branche en mono,
// états Loading archive... / No archived threads / No matching threads, carte d'erreur
// "Could not load every archive" + Try again, menu "Archived thread options"
// (Environment, Sort by archived date, Refresh archived threads), recherche en bas.

struct MobileArchivedThreadsScreen: View {
    @Bindable var store: FondationStoreViewModel
    @State private var query = ""
    @State private var newestFirst = true
    @State private var environmentFilter: String? = nil
    @State private var isLoading = true
    @State private var loadError: String? = nil
    @State private var confirmDelete: ThreadSummary?

    private struct Group: Identifiable {
        let id: String
        let projectName: String
        let monogram: String
        let threads: [ThreadSummary]
    }

    private var envLabel: String { msHostLabel(store) }

    private var groups: [Group] {
        let q = query.trimmingCharacters(in: .whitespaces)
        var list = store.archivedThreads.filter { q.isEmpty || $0.title.localizedCaseInsensitiveContains(q) }
        list.sort {
            let a = $0.archivedAtMs ?? $0.updatedAtMs, b = $1.archivedAtMs ?? $1.updatedAtMs
            return newestFirst ? a > b : a < b
        }
        if let env = environmentFilter, env != envLabel { list = [] }
        let projects = store.shell?.projects ?? []
        var order: [String] = []
        var byProject: [String: [ThreadSummary]] = [:]
        for t in list {
            if byProject[t.projectId] == nil { order.append(t.projectId) }
            byProject[t.projectId, default: []].append(t)
        }
        return order.map { pid in
            let p = projects.first { $0.id == pid }
            return Group(id: pid, projectName: p?.name ?? pid, monogram: p?.monogram ?? "?", threads: byProject[pid] ?? [])
        }
    }

    private var isFiltered: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty || environmentFilter != nil }
    private var hasCustomFilter: Bool { environmentFilter != nil || !newestFirst }

    var body: some View {
        let groups = self.groups
        MSPage(spacing: 0) {
            if let loadError {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Could not load every archive").font(.scaled(16, weight: .bold)).foregroundStyle(MStyle.danger)
                    Text(loadError).font(.scaled(14)).foregroundStyle(MStyle.muted)
                    Button("Try again") { Task { await reload() } }
                        .buttonStyle(.bordered).padding(.top, 8)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MStyle.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous).stroke(MStyle.danger.opacity(0.35), lineWidth: 1))
                .padding(.bottom, 16)
            }
            if groups.isEmpty {
                if isLoading && loadError == nil && store.settledThreads.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Loading archive...").font(.scaled(14)).foregroundStyle(MStyle.muted)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 64)
                } else {
                    // [ui-mode] Shared empty state (FondationUI).
                    FEmptyState(isFiltered ? "No matching chats" : "No archived chats", systemImage: "archivebox",
                                message: isFiltered ? "Try another search or environment." : "Chats you archive will appear here.")
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                }
            } else {
                ForEach(Array(groups.enumerated()), id: \.element.id) { gi, g in
                    projectLabel(g).padding(.top, gi == 0 ? 0 : 16)
                    VStack(spacing: 0) {
                        ForEach(Array(g.threads.enumerated()), id: \.element.id) { i, t in
                            if i > 0 { MSSeparator(inset: MSMetrics.hig.appIconTextInset) }
                            row(t)
                        }
                    }
                    .background(MStyle.card, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
                }
            }
        }
        .refreshable { await reload() }
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { bottomBar }
        .alert("Delete thread?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), presenting: confirmDelete) { t in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { Task { if let e = await store.deleteThreadPermanently(t.id) { MobileThreadPRLinks.alert("Could not delete thread", e) }; await reload() } }
        } message: { t in Text(t.title) }
        .task { await reload() }
    }

    private func projectLabel(_ g: Group) -> some View {
        HStack(spacing: 10) {
            Text(g.monogram).font(.scaled(10, weight: .bold)).foregroundStyle(MStyle.fg)
                .frame(width: 18, height: 18).background(MStyle.overlay.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(g.projectName.uppercased()).font(.scaled(12, weight: .medium)).tracking(0.5).foregroundStyle(MStyle.muted)
                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                Image(systemName: "desktopcomputer").font(.scaled(10))
                Text(envLabel).font(.scaled(11)).lineLimit(1)
            }
            .foregroundStyle(MStyle.tertiary)
        }
        .padding(.horizontal, MSMetrics.hig.textInset).padding(.bottom, 7)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// A tap opens the same choices as a long press (BT1: a tap on the row did nothing).
    private func row(_ t: ThreadSummary) -> some View {
        Menu { rowActions(t) } label: { rowContent(t) }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .foregroundStyle(MStyle.fg)
            .contextMenu { rowActions(t) }
            .accessibilityElement(children: .combine)
            .accessibilityHint("Shows Unarchive and Delete.")
            .accessibilityIdentifier("fd.archived.row.\(t.id)")
            .accessibilityActions {
                if !isBotProject(t.projectId) {
                    Button("Unarchive \(t.title)") { Task { await unarchive(t) } }
                }
                Button("Delete") { confirmDelete = t }
            }
    }

    @ViewBuilder private func rowActions(_ t: ThreadSummary) -> some View {
        // [bots] A deleted bot's home thread (`prj_bot_`) cannot come back: Delete only.
        if !isBotProject(t.projectId) {
            Button { Task { await unarchive(t) } } label: { Label("Unarchive", systemImage: "arrow.uturn.backward") }
        }
        Button(role: .destructive) { confirmDelete = t } label: { Label("Delete", systemImage: "trash") }
    }

    private func rowContent(_ t: ThreadSummary) -> some View {
        let subtitle = [envLabel, t.branch].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        // Icône de 30 pt aux coins de 8 pt, à 11 pt du haut de la ligne : 8 + 11 = rayon de la carte.
        return HStack(spacing: MSMetrics.iconGap) {
            Image(systemName: "archivebox.fill").font(.scaled(14)).foregroundStyle(MStyle.muted)
                .frame(width: MSMetrics.appIcon, height: MSMetrics.appIcon)
                .background(MStyle.overlay.opacity(0.06), in: RoundedRectangle(cornerRadius: MSMetrics.appIconRadius, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(t.title).font(.scaled(16, weight: .bold)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(FStyle.relative(t.archivedAtMs ?? t.updatedAtMs)).font(.scaled(12)).monospacedDigit()
                        .foregroundStyle(MStyle.tertiary).frame(minWidth: 30, alignment: .trailing)
                }
                if !subtitle.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch").font(.scaled(10)).foregroundStyle(MStyle.muted)
                        Text(subtitle).font(.scaled(11, design: .monospaced)).foregroundStyle(MStyle.tertiary).lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, MSMetrics.innerPad)
        .frame(minHeight: MSMetrics.iconRow)
        .contentShape(Rectangle())
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Menu {
                Section("Environment") {
                    MSMenuCheck(title: "All environments", on: environmentFilter == nil) { environmentFilter = nil }
                    MSMenuCheck(title: envLabel, on: environmentFilter == envLabel) { environmentFilter = envLabel }
                }
                Section("Sort by archived date") {
                    MSMenuCheck(title: "Newest first", on: newestFirst) { newestFirst = true }
                    MSMenuCheck(title: "Oldest first", on: !newestFirst) { newestFirst = false }
                }
                Button("Refresh archived threads") { Task { await reload() } }
            } label: {
                Image(systemName: hasCustomFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.scaled(22)).foregroundStyle(MStyle.fg)
                    .frame(width: 48, height: 48).mobileGlassCapsule()
            }
            .accessibilityLabel("Archived thread options")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(MStyle.muted)
                TextField("Search", text: $query).font(.scaled(17)).accessibilityLabel("Search archived threads")
            }
            .padding(.horizontal, 16).frame(height: 48).mobileGlassCapsule()
        }
        .padding(.horizontal, 24).padding(.bottom, -6)
    }

    private func unarchive(_ t: ThreadSummary) async {
        // Retire `archived_at_ms` (POST /api/threads/archive, archived: false) : le fil revient dans sa liste.
        let r = await store.archiveThreads([t.id], archived: false)
        if let message = r.failures[t.id] { MobileThreadPRLinks.alert("Could not unarchive thread", message) }
        await reload()
    }

    /// Lecture directe de /api/threads/archived : la vue garde l'erreur.
    private func reload() async {
        isLoading = true
        defer { isLoading = false }
        if let forced = ProcessInfo.processInfo.environment["FONDATION_ARCHIVE_ERROR"] ?? UserDefaults.standard.string(forKey: "FONDATION_ARCHIVE_ERROR") {
            loadError = forced
            return
        }
        do {
            let (_, resp) = try await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/threads/archived"))
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                loadError = "\(envLabel): HTTP \(http.statusCode)"
                return
            }
            loadError = nil
            await store.refreshArchivedThreads()
        } catch {
            loadError = "\(envLabel): \(FondationErrorText.describe(error))"
        }
    }
}
