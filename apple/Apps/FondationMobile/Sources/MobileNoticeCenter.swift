import SwiftUI
import UIKit
import UserNotifications
import FondationKit

// [notices] Mobile-native notices and notification management.
// - Banners and the bell inbox come from FondationKit's `NoticeSurfaceHost` (one surface for every
//   notice); this file only feeds it (host pressure through MSNotifier) and adapts the history.
// - Notification history: native list of recent notices and agent events (run finished, approval,
//   question, failure, host health, pull requests) with swipe actions (mark read, mute thread, delete).
// - Notification preferences shared with MSNotifier (MobileSettingsNotifications.swift): per-event
//   toggles, quiet hours, per-project mute, per-thread mute.
// - Storage, dedupe, coalescing, rate limit, badge and cross-device read state live in FondationKit's
//   NoticeCenter (design/notifications/inventory.md); this file adapts it to the iOS views.

extension View {
    /// Over the whole app, under the header of the page on screen: a request stays until someone answers it, and Back
    /// must answer meanwhile.
    func mobileNotices(_ center: NoticeCenter = .shared) -> some View {
        overlay { NoticeSurfaceHost(center: center).underMobileHeader() }
    }
}

// MARK: - Preferences

enum MobileNoticeEvent: String, Codable, CaseIterable, Sendable {
    case finished, approval, question, failed, hostHealth, error, pullRequest, info

    init(_ c: NoticeCategory) {
        switch c {
        case .turnFinished: self = .finished
        case .approval, .expired: self = .approval
        case .question: self = .question
        case .failed: self = .failed
        case .limit, .error: self = .error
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
        case .finished: return MStyle.emerald
        case .approval, .question, .pullRequest, .info: return MStyle.sky
        case .failed, .error: return MStyle.danger
        case .hostHealth: return MStyle.warning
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

    /// Run finished "Only when a thread needs you" (on by default: finished runs stay quiet).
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

/// iOS face of FondationKit's NoticeCenter: the history and badge live there; this adds the
/// per-thread mute list.
@MainActor
@Observable
final class MobileNoticeCenter {
    static let shared = MobileNoticeCenter()
    private static let legacyInboxKey = "fondation.mobile.inbox"
    private static let mutedThreadsKey = "fondation.mobile.notify.mutedThreads"

    private(set) var mutedThreads: Set<String>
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

// MARK: - Host pressure

/// Reads the machine's pressure every 20 s while the Chats list is on screen: feeds the thread
/// row icons (`MobileThreadHostPressureIcon`) and posts a host health notice to NoticeCenter
/// when a kind appears (history, and a notification when the app is not in front). No view of
/// its own: banners and the inbox are NoticeCenter's.
struct MobileHostPressureWatch: View {
    let store: FondationStoreViewModel
    @State private var pressure = MobileHostPressure.shared
    @AppStorage("fondation.mobile.notify.hostHealth") private var hostHealth = true

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: store.baseURL) {
                while !Task.isCancelled {
                    let before = Set(pressure.sample?.kinds ?? [])
                    await pressure.refresh(baseURL: store.baseURL)
                    record(before: before)
                    try? await Task.sleep(for: .seconds(20))
                }
            }
    }

    /// A pressure kind that appears is kept in the history (and notifies when the app is not active).
    private func record(before: Set<String>) {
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

// MARK: - Notification history

struct MobileNotificationInbox: View {
    var onOpenThread: ((String) -> Void)? = nil
    @State private var center = MobileNoticeCenter.shared
    @State private var askClear = false

    var body: some View {
        let today = center.inbox.filter { Calendar.current.isDateInToday($0.date) }
        let earlier = center.inbox.filter { !Calendar.current.isDateInToday($0.date) }
        FGroupedList {
            if !today.isEmpty { Section("Today") { ForEach(today) { row($0) } } }
            if !earlier.isEmpty { Section("Earlier") { ForEach(earlier) { row($0) } } }
        }
        .overlay {
            if center.inbox.isEmpty {
                ContentUnavailableView("No notifications", systemImage: "bell.slash",
                                       description: Text("Finished runs, approvals, failures and computer health show up here."))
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
                } label: { Image(systemName: "ellipsis") }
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
                    .glyphFont(15, weight: .semibold)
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
                    Circle().fill(MStyle.primary).frame(width: 8, height: 8).padding(.top, 6)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button { center.setRead(e.id, !e.read) } label: {
                Label(e.read ? "Mark as unread" : "Mark as read", systemImage: e.read ? "envelope.badge" : "envelope.open")
            }
            .tint(MStyle.primary)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) { withAnimation { center.remove(e.id) } } label: { Label("Delete", systemImage: "trash") }
            if let tid = e.threadId {
                Button { center.setMuted(thread: tid, !muted) } label: {
                    Label(muted ? "Unmute chat" : "Mute chat", systemImage: muted ? "bell" : "bell.slash")
                }
                .tint(.indigo)
            }
        }
        .contextMenu {
            Button(e.read ? "Mark as unread" : "Mark as read", systemImage: e.read ? "envelope.badge" : "envelope.open") {
                center.setRead(e.id, !e.read)
            }
            if let tid = e.threadId {
                Button(muted ? "Unmute chat" : "Mute chat", systemImage: muted ? "bell" : "bell.slash") {
                    center.setMuted(thread: tid, !muted)
                }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { center.remove(e.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(e.read ? "" : "Unread")
        .accessibilityHint(e.threadId == nil ? "" : "Opens the chat.")
    }

    private func open(_ tid: String) {
        if let onOpenThread { onOpenThread(tid) } else { NotificationCenter.default.post(name: .mobileB2PushThread, object: tid) }
    }
}
