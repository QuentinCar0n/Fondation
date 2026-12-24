import SwiftUI

#if os(iOS)
// iPhone and iPad Notifications sheet, opened by the bell (redesign 2026-12-19). An opaque grouped
// list in the style of the system Settings: "Needs you" (requests with their answer buttons, open
// approvals) only when something waits, a one-line "All clear" otherwise, then "Recent": a leading
// symbol in a soft rounded square, title, a short detail, relative time, an unread dot. Swipe a
// recent row to remove it; tap it to open its thread. One header: the title and a round close button,
// with a quiet "More" menu (Mark all as read, Clear recent) only when there is something to act on.
// The Mac keeps `NoticeInboxPanel` (AppNoticeViews.swift).

public struct NoticeInboxSheet: View {
    var center: NoticeCenter
    @Environment(\.colorScheme) private var scheme

    public init(center: NoticeCenter = .shared) {
        self.center = center
    }

    public var body: some View {
        // Requests first, then states (connection).
        let pending = center.pendingNotices.filter { $0.kind != .connection } + center.pendingNotices.filter { $0.kind == .connection }
        let approvals = center.openApprovals
        let recent = center.recentNotices
        let history = Array(center.history.filter { !($0.category.staysOpen && !$0.resolved) }.prefix(30))
        let needsYou = !pending.isEmpty || !approvals.isEmpty
        let hasRecent = !recent.isEmpty || !history.isEmpty
        NavigationStack {
            FGroupedList {
                if needsYou {
                    Section {
                        ForEach(pending) { NoticeRequestRow(notice: $0, center: center) }
                        ForEach(approvals) { r in
                            NoticeRecentRow(symbol: r.category.systemImage, tint: NoticeBannerStyle.tint(r.category), title: r.displayTitle,
                                            detail: r.body.isEmpty ? r.category.label : r.body, date: r.lastAt, unread: !r.read,
                                            opens: r.threadId != nil) { open(r) }
                        }
                    } header: {
                        sectionTitle("Needs you")
                    }
                } else {
                    Section {
                        HStack(spacing: 12) {
                            NoticeSymbolTile(symbol: "checkmark", tint: FStyle.done)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("All clear").textFont(.style(.body, weight: .medium)).foregroundStyle(.primary)
                                Text("Requests and approvals show up here.").textFont(.style(.subheadline)).foregroundStyle(FStyle.fgMuted(scheme))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("fd.notices.allClear")
                    }
                }
                Section {
                    ForEach(recent) { n in
                        NoticeRecentRow(symbol: n.kind.systemImage, tint: AppNoticeStyle.tint(n.kind, scheme), title: n.title,
                                        detail: n.outcomeLabel ?? (n.body.isEmpty ? n.kind.label : n.body),
                                        date: n.resolvedAt ?? n.createdAt, unread: false, opens: n.threadId != nil) {
                            if let t = n.threadId { close(); center.openThread(t) }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("Remove", systemImage: "trash", role: .destructive) { center.removeRecentNotice(n.id) }
                        }
                    }
                    ForEach(history) { r in
                        NoticeRecentRow(symbol: r.category.systemImage, tint: NoticeBannerStyle.tint(r.category), title: r.displayTitle,
                                        detail: r.body.isEmpty ? r.category.label : r.body, date: r.lastAt, unread: !r.read,
                                        opens: r.threadId != nil) { open(r) }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Remove", systemImage: "trash", role: .destructive) { center.remove(r.key) }
                            }
                            .swipeActions(edge: .leading) {
                                Button(r.read ? "Unread" : "Read", systemImage: r.read ? "envelope.badge" : "envelope.open") {
                                    center.setRead(r.key, !r.read)
                                }
                                .tint(FStyle.accent(scheme))
                            }
                            .contextMenu {
                                Button(r.read ? "Mark as unread" : "Mark as read", systemImage: r.read ? "envelope.badge" : "envelope.open") {
                                    center.setRead(r.key, !r.read)
                                }
                                Button("Remove", systemImage: "trash", role: .destructive) { center.remove(r.key) }
                            }
                    }
                    if !hasRecent {
                        Text("No recent notifications").textFont(.style(.subheadline)).foregroundStyle(FStyle.fgMuted(scheme))
                    }
                } header: {
                    sectionTitle("Recent")
                }
            }
            .animation(FMotion.snappy, value: pending.map(\.id) + approvals.map(\.key))
            .navigationTitle("Notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if #available(iOS 26.0, *) {
                        Button(role: .close) { close() }
                            .accessibilityIdentifier("fd.notices.close")
                    } else {
                        Button { close() } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("Close")
                            .accessibilityIdentifier("fd.notices.close")
                    }
                }
                if hasRecent {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Mark all as read", systemImage: "envelope.open") { center.markAllRead() }
                                .disabled(center.unreadCount == 0)
                            Button("Clear recent", systemImage: "trash", role: .destructive) {
                                center.clearRecentNotices()
                                center.clearHistory()
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .accessibilityLabel("More")
                        .accessibilityIdentifier("fd.notices.more")
                    }
                }
            }
        }
        // Full height: the list reads at once and nothing sits under a half-sheet edge.
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .presentationBackground(FStyle.canvas(scheme))
    }

    private func close() { center.inboxPresented = false }

    /// Section title in sentence case, muted at 5.9:1 (light) and 7:1 (dark) on the page.
    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .textFont(.style(.subheadline, weight: .semibold))
            .foregroundStyle(FStyle.fgMuted(scheme))
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }

    private func open(_ r: NoticeRecord) {
        if r.threadId != nil { close() }
        center.open(r)
    }
}

/// Leading symbol of a row: white glyph on a soft tinted rounded square, as in the system Settings.
struct NoticeSymbolTile: View {
    let symbol: String
    let tint: Color
    @ScaledMetric(relativeTo: .body) private var scaled: CGFloat = 30
    /// Grows with the text, up to a size that leaves the words room at accessibility sizes.
    private var side: CGFloat { min(scaled, 44) }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.5, weight: .semibold))
            .symbolVariant(.fill)
            .foregroundStyle(tint)
            .frame(width: side, height: side)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: side * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// One recent notice (or an open approval): symbol, title, a short detail, relative time, unread dot.
struct NoticeRecentRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let date: Date
    let unread: Bool
    let opens: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                NoticeSymbolTile(symbol: symbol, tint: tint)
                VStack(alignment: .leading, spacing: 2) {
                    // Time on the title line; at accessibility sizes it moves under the full title.
                    if typeSize.isAccessibilitySize {
                        titleText
                        timeText
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            titleText.lineLimit(2)
                            Spacer(minLength: 4)
                            timeText.fixedSize()
                        }
                    }
                    Text(detail)
                        .textFont(.style(.subheadline))
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        // The whole sentence, at its full height: a cut or squeezed line reads as
                        // clipped text in the accessibility audit (host-pressure notice, NT1).
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Circle()
                    .fill(unread ? FStyle.accent(scheme) : Color.clear)
                    .frame(width: 9, height: 9)
                    .padding(.top, 6) // on the title line, like the icon
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(unread ? "Unread" : "")
        .accessibilityHint(opens ? "Opens the chat." : "")
    }

    private var titleText: some View {
        Text(title).textFont(.style(.body, weight: unread ? .semibold : .regular)).foregroundStyle(.primary)
    }

    private var timeText: some View {
        Text(date, format: .relative(presentation: .named, unitsStyle: .abbreviated))
            .textFont(.style(.subheadline).monospacedDigit())
            .foregroundStyle(FStyle.fgMuted(scheme))
    }
}

/// A request that waits for an answer: symbol, title, detail, then its buttons on their own line
/// (Not now, then the primary answer trailing, as in system alerts).
struct NoticeRequestRow: View {
    let notice: AppNotice
    var center: NoticeCenter
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let tint = AppNoticeStyle.tint(notice.kind, scheme)
        let busy = center.answering.contains(notice.id)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                NoticeSymbolTile(symbol: notice.kind.systemImage, tint: tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(notice.title).textFont(.style(.body, weight: .semibold)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !notice.sentence.isEmpty {
                        Text(notice.sentence).textFont(.style(.subheadline)).foregroundStyle(FStyle.fgMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let code = notice.code {
                        ApprovalCodeText(code)
                            .textFont(.style(.title3, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                            .padding(.top, 4)
                    }
                    if let error = center.answerErrors[notice.id] {
                        Text(error).textFont(.style(.subheadline)).foregroundStyle(.red)
                    }
                    // At accessibility sizes the time goes under the text: beside it, it squeezed the title.
                    if typeSize.isAccessibilitySize { requestTime }
                }
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize { requestTime.fixedSize() }
            }
            .accessibilityElement(children: .combine)
            if !notice.actions.isEmpty {
                // One line of buttons when every label fits on one line; else one button per line
                // (three answers, "Always allow" and "Allow once", wrapped and clipped in a row).
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        HStack(spacing: 8) { actionButtons(busy: busy, oneLine: true) }
                    }
                    VStack(spacing: 8) { actionButtons(busy: busy, oneLine: false) }
                }
                .padding(.leading, typeSize.isAccessibilitySize ? 0 : 42)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(notice.kind.label). \(notice.title)")
    }

    @ViewBuilder private func actionButtons(busy: Bool, oneLine: Bool) -> some View {
        if busy { ProgressView().controlSize(.small) }
        ForEach(AppNoticeAction.displayOrder(notice.actions)) { a in
            Button { Task { await center.perform(a.id, on: notice.id) } } label: {
                Text(a.title).textFont(.style(.subheadline, weight: .semibold))
                    .lineLimit(oneLine ? 1 : nil)
                    .fixedSize(horizontal: oneLine, vertical: false)
                    .frame(maxWidth: .infinity).frame(minHeight: 30)
            }
            .modifier(RequestButtonStyle(role: a.role))
            .disabled(busy)
        }
    }

    private var requestTime: some View {
        Text(notice.createdAt, format: .relative(presentation: .named, unitsStyle: .abbreviated))
            .textFont(.style(.subheadline)).foregroundStyle(FStyle.fgMuted(scheme))
    }

    private struct RequestButtonStyle: ViewModifier {
        let role: AppNoticeAction.Role
        @Environment(\.colorScheme) private var scheme
        func body(content: Content) -> some View {
            let base = content.buttonBorderShape(.capsule).controlSize(.regular)
            switch role {
            case .primary: base.fAccentProminentButton(glass: false)
            case .secondary: base.buttonStyle(.bordered).tint(.primary)
            // "Not now" refuses, it destroys nothing: the same grey as in a chat (ApprovalCard).
            case .destructive: base.buttonStyle(.bordered).tint(.primary)
            }
        }
    }
}
#endif
