import SwiftUI

// Shared in-app notice UI for the Mac and iOS apps:
// - `NoticeBanner`: one compact row (icon, title, short detail, action, close);
// - `NoticeBannerHost`: the banners of `NoticeCenter`, one visible at a time plus "+N";
// - `NoticeStackLimit`: wraps any list of banners (the thread banners above the composer) and
//   shows only the most important one, with "+N more" to unfold the rest;
// - `NoticeHistoryList`: the notification history, tap to open the thread.

// MARK: - Stack priority

extension ContainerValues {
    /// Order inside `NoticeStackLimit`: the highest value is the one shown when folded.
    @Entry public var noticeStackPriority: Int = 0
}

public extension View {
    /// Priority of this banner inside a `NoticeStackLimit` (default 0; errors 2, warnings 1).
    func noticeStackPriority(_ p: Int) -> some View { containerValue(\.noticeStackPriority, p) }
}

// MARK: - Banner

public struct NoticeBannerStyle {
    public static func tint(_ c: NoticeCategory) -> Color {
        switch c {
        case .turnFinished: return FStyle.done
        case .approval, .question: return FStyle.working
        case .expired: return FStyle.hex(0xF59E0B)
        case .limit: return FStatus.needsYouColor
        case .failed, .error: return FStyle.removed
        case .pullRequest: return FStyle.working
        case .hostHealth: return FStyle.hex(0xF59E0B)
        case .info: return FStyle.working
        }
    }
}

/// One compact banner row. Same frame as the thread banners above the composer.
public struct NoticeBanner: View {
    @Environment(\.colorScheme) private var scheme
    let record: NoticeRecord
    let onOpen: (() -> Void)?
    let onClose: () -> Void
    var onSilence: ((NoticeDismissal) -> Void)?

    public init(record: NoticeRecord, onOpen: (() -> Void)?, onClose: @escaping () -> Void,
                onSilence: ((NoticeDismissal) -> Void)? = nil) {
        self.record = record
        self.onOpen = onOpen
        self.onClose = onClose
        self.onSilence = onSilence
    }

    private var tint: Color { NoticeBannerStyle.tint(record.category) }
    @Environment(\.dynamicTypeSize) private var typeSize

    public var body: some View {
        // Accessibility text sizes: the words take the width and wrap, and "Open" goes under them. Three lines each at
        // most: the banner stands over the chat.
        let large = typeSize.isAccessibilitySize
        HStack(alignment: large ? .firstTextBaseline : .center, spacing: 8) {
            Image(systemName: record.category.systemImage)
                .glyphFont(12, weight: .semibold)
                .foregroundStyle(tint)
                .frame(width: 16)
            if large {
                VStack(alignment: .leading, spacing: 4) { words; open }
            } else {
                HStack(spacing: 6) { words }
            }
            Spacer(minLength: 6)
            if !large { open }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .glyphFont(9, weight: .semibold)
                    .foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(width: 22, height: 22)
            }
            .iconTouch(22)
            .help("Dismiss")
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.leading, 12).padding(.trailing, 6)
        .textRow(height: 36)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FStyle.canvas(scheme))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.08)))
        }
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.25), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contextMenu {
            if let onSilence {
                Button("Mute this notice for 1 hour") {
                    onSilence(NoticeDismissal(scope: .key, value: record.key, until: Date().addingTimeInterval(3600)))
                }
                if let t = record.threadId {
                    Button("Don't notify for this chat") {
                        onSilence(NoticeDismissal(scope: .thread, value: t, until: nil))
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(record.category.label): \(record.title). \(record.body)")
    }

    @ViewBuilder private var words: some View {
        Text(record.title)
            .textFont(13, weight: .medium)
            .foregroundStyle(FStyle.textStrong(scheme))
            .textLines(1, large: 3)
            .layoutPriority(1)
        if !record.body.isEmpty {
            Text(record.body)
                .textFont(12)
                .foregroundStyle(FStyle.fgMuted(scheme))
                .textLines(1, large: 3)
                .truncationMode(.tail)
        }
        if record.count > 1 {
            Text("\u{00D7}\(record.count)")
                .textFont(11, weight: .semibold).monospacedDigit()
                .foregroundStyle(FStyle.fgMuted(scheme))
                .padding(.horizontal, 5).padding(.vertical, 1).frame(minHeight: 16)
                .background(FStyle.pill(scheme), in: Capsule())
                .accessibilityLabel("\(record.count) times")
        }
    }

    @ViewBuilder private var open: some View {
        if let onOpen {
            Button(action: onOpen) {
                Text("Open")
                    .textFont(12, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
                    .padding(.horizontal, 9).frame(minHeight: 24)
                    .background(FStyle.pill(scheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open chat")
        }
    }
}

/// "+N" chip that folds and unfolds a stack.
struct NoticeMoreChip: View {
    @Environment(\.colorScheme) private var scheme
    let hidden: Int
    let expanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(expanded ? "Show less" : "+\(hidden) more")
                    .textFont(11, weight: .semibold).monospacedDigit()
                Image(systemName: expanded ? "chevron.down" : "chevron.up")
                    .glyphFont(8, weight: .bold)
            }
            .foregroundStyle(FStyle.fgMuted(scheme))
            .padding(.horizontal, 8).frame(minHeight: 20)
            .background(FStyle.canvas(scheme), in: Capsule())
            .overlay(Capsule().strokeBorder(FStyle.border(scheme), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "Show fewer notices" : "\(hidden) more notices")
    }
}

// MARK: - Host

/// The banners of `NoticeCenter`. Put one above the composer (`.composer`) and one in the window
/// overlay (`.fallback`): the fallback shows only when no composer host is on screen.
/// `.embedded` renders every banner as its own subview, for a surrounding `NoticeStackLimit`
/// that folds them together with the thread banners (one visible in all).
public struct NoticeBannerHost: View {
    public enum Placement { case composer, embedded, fallback }
    let placement: Placement
    var center: NoticeCenter
    /// Space around the banner, applied only while one shows (no empty gap otherwise).
    var insets: EdgeInsets
    /// The chat on screen waits for an answer: only what also needs the person shows above it.
    /// The rest ("Finished" in another chat) stays in the chat list and the bell.
    var urgentOnly: Bool
    @State private var expanded = false

    public init(placement: Placement, center: NoticeCenter = .shared, insets: EdgeInsets = EdgeInsets(), urgentOnly: Bool = false) {
        self.placement = placement
        self.urgentOnly = urgentOnly
        self.center = center
        self.insets = insets
    }

    public var body: some View {
        switch placement {
        case .embedded:
            // Each banner is its own subview; the surrounding NoticeStackLimit folds them.
            ForEach(center.banners.filter { !urgentOnly || $0.record.priority >= .high }) { b in
                banner(b).noticeStackPriority(b.record.priority >= .high ? 1 : b.record.priority == .low ? -1 : 0)
            }
        case .composer:
            // Always present (zero size when empty) so the fallback host knows a composer is on screen.
            VStack(spacing: 0) { stacked }
                .onAppear { center.composerHostAppeared() }
                .onDisappear { center.composerHostDisappeared() }
        case .fallback:
            stacked
        }
    }

    @ViewBuilder private var stacked: some View {
        let list = center.banners
        let show = placement == .composer || center.composerHosts == 0
        Group {
            if show, let first = list.first {
                VStack(spacing: 4) {
                    if list.count > 1 {
                        NoticeMoreChip(hidden: list.count - 1, expanded: expanded) { withAnimation(.snappy) { expanded.toggle() } }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    if expanded {
                        ForEach(list.prefix(5)) { banner($0) }
                    } else {
                        banner(first).id(first.id)
                    }
                }
                .padding(insets)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .onChange(of: list.count) { _, n in if n <= 1 { expanded = false } }
            }
        }
        .animation(.spring(duration: 0.3, bounce: 0.15), value: list.map(\.id))
    }

    private func banner(_ b: NoticeBannerItem) -> some View {
        let r = b.record
        return NoticeBanner(
            record: r,
            onOpen: r.threadId == nil ? nil : { center.open(r) },
            onClose: { withAnimation(.snappy) { center.dismissBanner(r.key) } },
            onSilence: { d in withAnimation(.snappy) { center.dismissBanner(r.key, dismissal: d) } })
        .transition(.opacity)
    }
}

// MARK: - Composer anchor

private struct NoticeComposerAnchor: ViewModifier {
    var center: NoticeCenter
    func body(content: Content) -> some View {
        content
            .onAppear { center.composerHostAppeared() }
            .onDisappear { center.composerHostDisappeared() }
    }
}

public extension View {
    /// Marks a composer area that shows `NoticeBannerHost(placement: .embedded)`, so the window
    /// fallback host stays hidden while it is on screen.
    func noticeComposerAnchor(_ center: NoticeCenter = .shared) -> some View {
        modifier(NoticeComposerAnchor(center: center))
    }
}

// MARK: - Stack limit

/// Shows only the most important of its banners (by `noticeStackPriority`, then order), with a
/// "+N more" chip that unfolds the others. Every banner stays in the view tree (its timers and
/// tasks keep running); folded ones take no space. Banners measured empty (a view that renders
/// an empty container) do not count.
public struct NoticeStackLimit<Content: View>: View {
    let spacing: CGFloat
    let content: Content
    @State private var expanded = false
    /// Subviews seen with a non-zero height, by subview id.
    @State private var nonEmpty: Set<AnyHashable> = []

    public init(spacing: CGFloat = 6, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        Group(subviews: content) { subviews in
            let live = subviews.filter { nonEmpty.contains(AnyHashable($0.id)) }
            let top = live.enumerated().max { a, b in
                let pa = a.element.containerValues.noticeStackPriority, pb = b.element.containerValues.noticeStackPriority
                return pa != pb ? pa < pb : a.offset > b.offset
            }?.element.id
            let shownIds: Set<AnyHashable> = expanded ? Set(live.map { AnyHashable($0.id) }) : Set(top.map { [AnyHashable($0)] } ?? [])
            let firstShown = subviews.first { shownIds.contains(AnyHashable($0.id)) }?.id
            VStack(spacing: 0) {
                if live.count > 1 {
                    NoticeMoreChip(hidden: live.count - 1, expanded: expanded) {
                        withAnimation(.snappy) { expanded.toggle() }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.bottom, spacing)
                }
                ForEach(subviews) { sv in
                    let id = AnyHashable(sv.id)
                    let shown = shownIds.contains(id)
                    sv
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: Bool.self, of: { $0.size.height > 0.5 }) { has in
                            if has { nonEmpty.insert(id) } else { nonEmpty.remove(id) }
                        }
                        .padding(.top, shown && sv.id != firstShown ? spacing : 0)
                        .frame(height: shown ? nil : 0, alignment: .top)
                        .clipped()
                        .opacity(shown ? 1 : 0)
                        .allowsHitTesting(shown)
                        .accessibilityHidden(!shown)
                }
            }
            .onChange(of: live.count) { _, n in if n <= 1 { expanded = false } }
        }
    }
}

// MARK: - History

/// The notification history: newest first, unread dot, tap opens the thread.
public struct NoticeHistoryList: View {
    @Environment(\.colorScheme) private var scheme
    var center: NoticeCenter
    var limit: Int?

    public init(center: NoticeCenter = .shared, limit: Int? = nil) {
        self.center = center
        self.limit = limit
    }

    public var body: some View {
        let rows = limit.map { Array(center.history.prefix($0)) } ?? center.history
        VStack(spacing: 0) {
            if rows.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "bell.slash").glyphFont(20).foregroundStyle(FStyle.fgMuted(scheme))
                    Text("No notifications yet").textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                    Text("Finished turns, approvals, failures and pull request updates show up here.")
                        .textFont(12).foregroundStyle(FStyle.fgMuted(scheme)).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                if i > 0 { Rectangle().fill(FStyle.divider(scheme)).frame(height: 1) }
                NoticeHistoryRow(record: r, center: center)
            }
        }
    }
}

/// Time of a notice: "6m" as in the chat lists, read in full by VoiceOver ("6 minutes ago").
struct NoticeTime: View {
    let date: Date

    init(_ date: Date) { self.date = date }

    var body: some View {
        Text(FStyle.relative(Int64(date.timeIntervalSince1970 * 1000)))
            .accessibilityLabel(Text(date, format: .relative(presentation: .named, unitsStyle: .wide)))
    }
}

public struct NoticeHistoryRow: View {
    @Environment(\.colorScheme) private var scheme
    let record: NoticeRecord
    var center: NoticeCenter

    public init(record: NoticeRecord, center: NoticeCenter = .shared) {
        self.record = record
        self.center = center
    }

    public var body: some View {
        let tint = NoticeBannerStyle.tint(record.category)
        Button { center.open(record) } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: record.category.systemImage)
                    .glyphFont(12, weight: .semibold)
                    .foregroundStyle(tint)
                    .frame(width: 24, height: 24)
                    .background(tint.opacity(0.14), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(record.displayTitle)
                            .textFont(13, weight: record.read ? .regular : .semibold)
                            .foregroundStyle(FStyle.textStrong(scheme))
                            .textLines(1)
                        Spacer(minLength: 4)
                        NoticeTime(record.lastAt)
                            .textFont(11)
                            .foregroundStyle(FStyle.fgMuted(scheme))
                    }
                    Text(record.body.isEmpty ? record.category.label : record.body)
                        .textFont(12)
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .textLines(2)
                }
                Circle().fill(record.read ? Color.clear : FStyle.working).frame(width: 7, height: 7).padding(.top, 6)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(record.read ? "Mark as unread" : "Mark as read") { center.setRead(record.key, !record.read) }
            if let t = record.threadId {
                if center.isDismissed(thread: t) {
                    Button("Notify for this chat again") { center.removeDismissal(scope: .thread, value: t) }
                } else {
                    Button("Don't notify for this chat") {
                        center.dismissBanner(record.key, dismissal: NoticeDismissal(scope: .thread, value: t, until: nil))
                    }
                }
            }
            Button("Delete", role: .destructive) { center.remove(record.key) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(record.read ? "" : "Unread")
        .accessibilityHint(record.threadId == nil ? "" : "Opens the chat.")
    }
}
