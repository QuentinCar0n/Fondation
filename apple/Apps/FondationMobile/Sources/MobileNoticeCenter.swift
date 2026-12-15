import SwiftUI
import UIKit
import UserNotifications
import FondationKit

// [notices] Mobile-native notices and notification management.
// - One compact glass pill near the top of the Chats list (Dynamic Island-like), one notice at a time
//   plus a count; a tap opens a sheet with the details and actions, a swipe up dismisses it.
// - Notification history: native list of recent notices and agent events (run finished, approval,
//   question, failure, host health, pull requests) with swipe actions (mark read, mute thread, delete).
// - Notification preferences shared with MSNotifier (MobileSettingsNotifications.swift): per-event
//   toggles, quiet hours, per-project mute, per-thread mute.
// - Storage, dedupe, coalescing, rate limit, badge and cross-device read state live in FondationKit's
//   NoticeCenter (design/notifications/inventory.md); this file adapts it to the iOS views.

// MARK: - Preferences

enum MobileNoticeEvent: String, Codable, CaseIterable, Sendable {
    case finished, approval, question, failed, hostHealth, error, pullRequest, info

    init(_ c: NoticeCategory) {
        switch c {
        case .turnFinished: self = .finished
        case .approval: self = .approval
        case .question: self = .question
        case .failed: self = .failed
        case .error: self = .error
        case .pullRequest: self = .pullRequest
        case .hostHealth: self = .hostHealth
        case .info: self = .info
        }
    }

    var category: NoticeCategory {
        switch self {
        case .finished: return .turnFinished
        case .approval: return .approval
        case .question: return .question
        case .failed: return .failed
        case .error: return .error
        case .pullRequest: return .pullRequest
        case .hostHealth: return .hostHealth
        case .info: return .info
        }
    }

    var icon: String { category.systemImage }

    var tint: Color {
        switch self {
        case .finished: return T3M.emerald
        case .approval, .question, .pullRequest, .info: return T3M.sky
        case .failed, .error: return T3M.danger
        case .hostHealth: return T3M.warning
        }
    }
}

enum MobileNotificationPrefs {
    static let onlyNeededKey = "fondation.mobile.notifyOnlyWhenNeeded"
    static let quietKey = "fondation.mobile.quiet.enabled"
    static let quietStartKey = "fondation.mobile.quiet.start"
    static let quietEndKey = "fondation.mobile.quiet.end"
    static let mutedProjectsKey = "fondation.mobile.notify.mutedProjects"
    static let soundKey = "fondation.mobile.notify.sound"
    static let inAppKey = "fondation.mobile.notify.inApp"
    static let deviceKey = "fondation.mobile.deviceNotifications"

    static func key(_ e: MobileNoticeEvent) -> String { "fondation.mobile.notify.\(e.rawValue)" }

    /// Run finished follows T3's "Only when a thread needs you" (on by default: finished runs stay quiet).
    static func enabled(_ e: MobileNoticeEvent) -> Bool {
        let d = UserDefaults.standard
        if e == .finished { return !(d.object(forKey: onlyNeededKey) as? Bool ?? true) }
        if e == .info { return true }
        return d.object(forKey: key(e)) as? Bool ?? true
    }

    /// The iOS switches as NoticeCenter preferences.
    @MainActor static func noticePreferences() -> NoticePreferences {
        let d = UserDefaults.standard
        let off = Set(MobileNoticeEvent.allCases.filter { !enabled($0) }.map(\.category))
        return NoticePreferences(system: d.bool(forKey: deviceKey),
                                 sound: d.object(forKey: soundKey) as? Bool ?? true,
                                 inApp: d.object(forKey: inAppKey) as? Bool ?? true,
                                 mutedThreads: MobileNoticeCenter.shared.mutedThreads,
                                 mutedProjects: mutedProjects,
                                 disabledCategories: off)
    }

    static var mutedProjects: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: mutedProjectsKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: mutedProjectsKey) }
    }

    /// Minutes since midnight; quiet hours default to 22:00 to 07:00.
    static var quietStart: Int { UserDefaults.standard.object(forKey: quietStartKey) as? Int ?? 22 * 60 }
    static var quietEnd: Int { UserDefaults.standard.object(forKey: quietEndKey) as? Int ?? 7 * 60 }

    static func inQuietHours(_ now: Date = Date()) -> Bool {
        guard UserDefaults.standard.bool(forKey: quietKey) else { return false }
        let c = Calendar.current.dateComponents([.hour, .minute], from: now)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        let s = quietStart, e = quietEnd
        if s == e { return false }
        return s < e ? (m >= s && m < e) : (m >= s || m < e)
    }
}

// MARK: - Store

struct MobileInboxEntry: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let event: MobileNoticeEvent
    let title: String
    let body: String
    let threadId: String?
    let projectId: String?
    let date: Date
    var read: Bool

    init(id: String, event: MobileNoticeEvent, title: String, body: String, threadId: String?, projectId: String?,
         date: Date, read: Bool) {
        self.id = id
        self.event = event
        self.title = title
        self.body = body
        self.threadId = threadId
        self.projectId = projectId
        self.date = date
        self.read = read
    }

    init(_ r: NoticeRecord) {
        self.init(id: r.key, event: MobileNoticeEvent(r.category), title: r.displayTitle, body: r.body,
                  threadId: r.threadId, projectId: r.projectId, date: r.lastAt, read: r.read)
    }
}

/// A notice shown in the pill until it clears or the user dismisses it (errors, information).
struct MobileTransientNotice: Identifiable, Equatable {
    let id: String
    let event: MobileNoticeEvent
    let title: String
    let detail: String
    var threadId: String? = nil
}

/// iOS face of FondationKit's NoticeCenter: the history and badge live there; this adds the
/// per-thread mute list and the pill's transient notices.
@MainActor
@Observable
final class MobileNoticeCenter {
    static let shared = MobileNoticeCenter()
    private static let legacyInboxKey = "fondation.mobile.inbox"
    private static let mutedThreadsKey = "fondation.mobile.notify.mutedThreads"

    private(set) var mutedThreads: Set<String>
    private(set) var transient: [MobileTransientNotice] = []
    private var notices: NoticeCenter { NoticeCenter.shared }

    var inbox: [MobileInboxEntry] { notices.history.map(MobileInboxEntry.init) }
    var unreadCount: Int { notices.unreadCount }

    init() {
        mutedThreads = Set(UserDefaults.standard.stringArray(forKey: Self.mutedThreadsKey) ?? [])
        // The old inbox moved to NoticeCenter's history; it is not migrated (recent notices only).
        UserDefaults.standard.removeObject(forKey: Self.legacyInboxKey)
        #if DEBUG
        // Test hook: `-FONDATION_TEST_INBOX 1` seeds a few entries for captures.
        if UserDefaults.standard.bool(forKey: "FONDATION_TEST_INBOX"), NoticeCenter.shared.history.isEmpty { seed() }
        #endif
    }

    func setRead(_ id: String, _ read: Bool) { notices.setRead(id, read) }

    /// Marks every entry of a thread as read (the thread was opened), here and on the other devices.
    func markThreadRead(_ threadId: String) { notices.markThreadReadLocally(threadId) }

    func markAllRead() { notices.markAllRead() }

    func remove(_ id: String) { notices.remove(id) }

    func clear() { notices.clearHistory() }

    func isMuted(thread: String?) -> Bool { thread.map(mutedThreads.contains) ?? false }

    func setMuted(thread: String, _ muted: Bool) {
        if muted { mutedThreads.insert(thread) } else { mutedThreads.remove(thread) }
        UserDefaults.standard.set(Array(mutedThreads).sorted(), forKey: Self.mutedThreadsKey)
    }

    /// Shows a notice in the pill and records it once: the same id again only refreshes it
    /// (no new animation, no second history entry; NoticeCenter counts the repeat).
    func post(_ n: MobileTransientNotice) {
        if let i = transient.firstIndex(where: { $0.id == n.id }) {
            transient[i] = n
        } else {
            transient.insert(n, at: 0)
        }
        // The pill shows it already: the history keeps it without a second banner.
        notices.submit(NoticeDraft(key: "notice.\(n.id)", category: n.event.category, title: n.title, body: n.detail,
                                   threadId: n.threadId), banner: false)
    }

    func dismiss(_ id: String) { transient.removeAll { $0.id == id } }

    #if DEBUG
    private func seed() {
        let rows: [(NoticeCategory, String, String)] = [
            (.approval, "Refactor sync engine", "Needs your approval: run `cargo test --workspace`"),
            (.turnFinished, "Fix login redirect", "Finished in 4m 12s"),
            (.hostHealth, "Mac is low on memory", "Agents keep waiting while the system frees up memory."),
            (.failed, "Update dependencies", "Failed: provider returned an error"),
            (.question, "Write release notes", "Needs your answer"),
        ]
        for (i, r) in rows.enumerated() {
            notices.submit(NoticeDraft(key: "seed.\(i)", category: r.0, title: r.1, body: r.2))
        }
    }
    #endif
}

// MARK: - Active notices (pill)

/// What the pill can show, by priority: errors, host pressure, information.
private struct MobileActiveNotice: Identifiable, Equatable {
    enum Source: Equatable { case pressure([String]), transient(MobileTransientNotice), banner(NoticeRecord) }
    let id: String
    let source: Source
    let title: String
    let short: String
    let event: MobileNoticeEvent
    let priority: Int
}

private extension View {
    /// Liquid Glass on iOS 26, material before.
    @ViewBuilder func noticeGlass<S: Shape>(_ shape: S, tint: Color) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(tint.opacity(0.12)).interactive(), in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
                .overlay(shape.stroke(tint.opacity(0.25), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        }
    }
}

/// Top pill of the Chats list. Expanded for a few seconds when a notice arrives, then compact
/// (icon and short label), like the Dynamic Island. Hidden when nothing needs attention.
struct MobileNoticePill: View {
    let store: FondationStoreViewModel
    let onOpenThread: (String) -> Void
    @State private var pressure = MobileHostPressure.shared
    @State private var center = MobileNoticeCenter.shared
    @State private var notices_ = NoticeCenter.shared
    @State private var expanded = true
    @State private var drag: CGFloat = 0
    @State private var showSheet = false
    @State private var announced: String?
    @AppStorage("fondation.mobile.notify.hostHealth") private var hostHealth = true

    private var notices: [MobileActiveNotice] {
        var out: [MobileActiveNotice] = []
        for n in center.transient {
            out.append(.init(id: "t.\(n.id)", source: .transient(n), title: n.title, short: n.title, event: n.event,
                             priority: n.event == .error ? 0 : 2))
        }
        // NoticeCenter banners (other threads) when no composer shows them; machine health stays
        // with the pressure source below, the pill's own notices with the transient list above.
        if notices_.composerHosts == 0 {
            for b in notices_.banners where b.record.category != .hostHealth && !b.record.key.hasPrefix("notice.") {
                let r = b.record
                out.append(.init(id: "b.\(r.key)", source: .banner(r), title: r.body.isEmpty ? r.displayTitle : "\(r.displayTitle): \(r.body)",
                                 short: r.displayTitle, event: MobileNoticeEvent(r.category), priority: r.priority >= .high ? 0 : 2))
            }
        }
        let kinds = store.isConnected && hostHealth ? pressure.shownKinds() : []
        if let first = kinds.first {
            let name = store.shell?.environment.name
            out.append(.init(id: "p.\(kinds.joined(separator: ","))", source: .pressure(kinds),
                             title: MobileHostPressure.kindTitle(first, name: name),
                             short: MobileHostPressure.kindTitle(first, name: nil), event: .hostHealth, priority: 1))
        }
        return out.sorted { $0.priority < $1.priority }
    }

    var body: some View {
        let list = notices
        VStack(spacing: 0) {
            if let top = list.first {
                pill(top, count: list.count)
                    .offset(y: min(0, drag))
                    .opacity(1 - min(1, Double(-min(0, drag)) / 80))
                    .gesture(DragGesture(minimumDistance: 8)
                        .onChanged { drag = $0.translation.height }
                        .onEnded { v in
                            if v.translation.height < -30 { dismiss(top) }
                            withAnimation(.snappy) { drag = 0 }
                        })
                    .transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.8, anchor: .top)))
                    .id(top.id)
            }
        }
        .animation(.spring(duration: 0.4, bounce: 0.25), value: list.map(\.id))
        .animation(.spring(duration: 0.35, bounce: 0.2), value: expanded)
        .sensoryFeedback(trigger: list.first?.id) { _, new in
            // NoticeCenter banners already played their haptic when they arrived.
            guard new != nil, let top = list.first, !top.id.hasPrefix("b.") else { return nil }
            return top.event == .error ? .error : .warning
        }
        .task(id: list.first?.id) {
            guard let top = list.first else { return }
            expanded = true
            if announced != top.id {
                announced = top.id
                AccessibilityNotification.Announcement(top.title).post()
            }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { expanded = false }
        }
        .task(id: store.baseURL) {
            while !Task.isCancelled {
                let before = Set(pressure.sample?.kinds ?? [])
                await pressure.refresh(baseURL: store.baseURL)
                recordPressure(before: before)
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .sheet(isPresented: $showSheet) {
            MobileNoticeSheet(store: store, onOpenThread: { id in showSheet = false; onOpenThread(id) })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func pill(_ n: MobileActiveNotice, count: Int) -> some View {
        Button {
            if case .banner(let r) = n.source, r.threadId != nil { notices_.open(r) } else { showSheet = true }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: n.event.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(n.event.tint)
                    .symbolEffect(.pulse, options: .repeat(2), value: n.id)
                Text(expanded ? n.title : n.short)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(T3M.fg)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                if count > 1 {
                    Text("+\(count - 1)")
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .foregroundStyle(T3M.fg)
                        .padding(.horizontal, 6).frame(height: 20)
                        .background(T3M.fg.opacity(0.14), in: Capsule())
                }
                if expanded {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(T3M.muted)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .noticeGlass(Capsule(), tint: n.event.tint)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count > 1 ? "\(n.title), and \(count - 1) more" : n.title)
        .accessibilityHint("Opens details. Swipe up to dismiss.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Dismiss notice") { dismiss(n) }
    }

    private func dismiss(_ n: MobileActiveNotice) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.snappy) {
            switch n.source {
            case .pressure: pressure.hide(.untilClear)
            case .transient(let t): center.dismiss(t.id)
            case .banner(let r): notices_.dismissBanner(r.key)
            }
        }
    }

    /// A pressure kind that appears is kept in the history (and notifies when the app is not active).
    private func recordPressure(before: Set<String>) {
        guard hostHealth, let s = pressure.sample else { return }
        let name = store.shell?.environment.name
        for kind in s.kinds where !before.contains(kind) {
            let title = MobileHostPressure.kindTitle(kind, name: name)
            let body = MobileHostPressure.explanation(kind, diskFree: s.disk_free_bytes)
            // NoticeCenter keeps it once per kind and hour, and alerts only when the app is not in front.
            MSNotifier.shared.notifyHostHealth(title: title, body: body, kind: kind)
        }
    }
}

// MARK: - Details sheet

struct MobileNoticeSheet: View {
    let store: FondationStoreViewModel
    let onOpenThread: (String) -> Void
    @Environment(\.dismiss) private var close
    @State private var pressure = MobileHostPressure.shared
    @State private var center = MobileNoticeCenter.shared
    @State private var askDismiss = false

    var body: some View {
        let kinds = store.isConnected ? pressure.shownKinds() : []
        let name = store.shell?.environment.name
        NavigationStack {
            List {
                ForEach(center.transient) { n in
                    Section {
                        Label { Text(n.title).font(.headline) } icon: { Image(systemName: n.event.icon).foregroundStyle(n.event.tint) }
                        if !n.detail.isEmpty {
                            Text(n.detail).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        if let tid = n.threadId {
                            Button("Open thread") { center.dismiss(n.id); onOpenThread(tid) }
                        }
                        Button("Copy details") { UIPasteboard.general.string = "\(n.title)\n\(n.detail)" }
                        Button("Dismiss", role: .destructive) { withAnimation { center.dismiss(n.id) } }
                    }
                }
                if let first = kinds.first {
                    Section {
                        Label { Text(MobileHostPressure.kindTitle(first, name: name)).font(.headline) } icon: {
                            Image(systemName: MobileNoticeEvent.hostHealth.icon).foregroundStyle(T3M.warning)
                        }
                        ForEach(kinds, id: \.self) { kind in
                            VStack(alignment: .leading, spacing: 4) {
                                if kinds.count > 1 {
                                    Text(MobileHostPressure.kindTitle(kind, name: name)).font(.subheadline.weight(.medium))
                                }
                                Text(MobileHostPressure.explanation(kind, diskFree: pressure.sample?.disk_free_bytes))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        Button("Dismiss notice") { askDismiss = true }
                    }
                    if let agents = pressure.sample?.heaviest_agents, !agents.isEmpty {
                        Section("Heaviest agents") {
                            ForEach(agents) { a in
                                MobileHostPressureAgentRow(store: store, agent: a, onOpenThread: onOpenThread)
                            }
                        }
                    }
                }
                if center.transient.isEmpty && kinds.isEmpty {
                    ContentUnavailableView("All clear", systemImage: "checkmark.circle",
                                           description: Text("Nothing needs your attention right now."))
                        .listRowBackground(Color.clear)
                }
                Section {
                    NavigationLink {
                        MobileNotificationInbox(onOpenThread: onOpenThread)
                    } label: {
                        LabeledContent {
                            if center.unreadCount > 0 { Text("\(center.unreadCount) unread") }
                        } label: {
                            Label("Notification history", systemImage: "bell")
                        }
                    }
                }
            }
            .navigationTitle("Notices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { close() } }
            }
            // T3 HostPressurePill "Dismiss notice": Until it clears / 1 hour / Tomorrow.
            .confirmationDialog("Dismiss notice", isPresented: $askDismiss, titleVisibility: .visible) {
                Button("Until it clears") { hide(.untilClear) }
                Button("1 hour") { hide(.hour) }
                Button("Tomorrow") { hide(.tomorrow) }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func hide(_ h: MobileHostPressure.Hide) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation { pressure.hide(h) }
        if center.transient.isEmpty { close() }
    }
}

// MARK: - Notification history

struct MobileNotificationInbox: View {
    var onOpenThread: ((String) -> Void)? = nil
    @State private var center = MobileNoticeCenter.shared
    @State private var askClear = false

    var body: some View {
        let today = center.inbox.filter { Calendar.current.isDateInToday($0.date) }
        let earlier = center.inbox.filter { !Calendar.current.isDateInToday($0.date) }
        List {
            if !today.isEmpty { Section("Today") { ForEach(today) { row($0) } } }
            if !earlier.isEmpty { Section("Earlier") { ForEach(earlier) { row($0) } } }
        }
        .overlay {
            if center.inbox.isEmpty {
                ContentUnavailableView("No notifications", systemImage: "bell.slash",
                                       description: Text("Finished runs, approvals, failures and machine health show up here."))
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Mark all as read", systemImage: "envelope.open") { center.markAllRead() }
                        .disabled(center.unreadCount == 0)
                    Button("Clear all", systemImage: "trash", role: .destructive) { askClear = true }
                        .disabled(center.inbox.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("More")
            }
        }
        .confirmationDialog("Clear all notifications?", isPresented: $askClear, titleVisibility: .visible) {
            Button("Clear all", role: .destructive) { withAnimation { center.clear() } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func row(_ e: MobileInboxEntry) -> some View {
        let muted = center.isMuted(thread: e.threadId)
        return Button {
            center.setRead(e.id, true)
            if let tid = e.threadId { open(tid) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: e.event.icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(e.event.tint)
                    .frame(width: 30, height: 30)
                    .background(e.event.tint.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(e.title).font(.subheadline.weight(e.read ? .regular : .semibold)).lineLimit(1)
                        if muted { Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary) }
                        Spacer(minLength: 4)
                        Text(e.date, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(e.body).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                if !e.read {
                    Circle().fill(T3M.primary).frame(width: 8, height: 8).padding(.top, 6)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button { center.setRead(e.id, !e.read) } label: {
                Label(e.read ? "Mark as unread" : "Mark as read", systemImage: e.read ? "envelope.badge" : "envelope.open")
            }
            .tint(T3M.primary)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) { withAnimation { center.remove(e.id) } } label: { Label("Delete", systemImage: "trash") }
            if let tid = e.threadId {
                Button { center.setMuted(thread: tid, !muted) } label: {
                    Label(muted ? "Unmute thread" : "Mute thread", systemImage: muted ? "bell" : "bell.slash")
                }
                .tint(.indigo)
            }
        }
        .contextMenu {
            Button(e.read ? "Mark as unread" : "Mark as read", systemImage: e.read ? "envelope.badge" : "envelope.open") {
                center.setRead(e.id, !e.read)
            }
            if let tid = e.threadId {
                Button(muted ? "Unmute thread" : "Mute thread", systemImage: muted ? "bell" : "bell.slash") {
                    center.setMuted(thread: tid, !muted)
                }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { center.remove(e.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(e.read ? "" : "Unread")
        .accessibilityHint(e.threadId == nil ? "" : "Opens the thread.")
    }

    private func open(_ tid: String) {
        if let onOpenThread { onOpenThread(tid) } else { NotificationCenter.default.post(name: .mobileB2PushThread, object: tid) }
    }
}
