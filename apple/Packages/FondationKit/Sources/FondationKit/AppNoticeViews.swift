import SwiftUI

// The one place notices show in the Mac and iOS apps (AppNotice.swift):
// - `NoticeSurfaceHost`: put once over the window. Shows the banner of the newest request at
//   the top (Liquid Glass, inline buttons) and presents the inbox (a sheet on iOS, a panel
//   under the bell on the Mac);
// - `NoticeInboxButton`: the bell, with the number of things that wait for an answer;
// - `NoticeInbox`: "Needs you" (requests with their buttons, open approvals) and "Recent".

// MARK: - Style

enum AppNoticeStyle {
    static func tint(_ kind: AppNoticeKind, _ scheme: ColorScheme) -> Color {
        switch kind {
        case .deviceApproval, .pairingRequest, .botApproval, .extensionApproval: return FStyle.accent(scheme)
        case .remoteDesktopConsent: return .orange
        case .connection: return .orange
        case .runFinished: return FStyle.done
        case .runFailed: return FStyle.removed
        case .info: return FStyle.fgMuted(scheme)
        case .extensionStopped: return .orange
        }
    }
}

extension EnvironmentValues {
    /// Offscreen renders (ImageRenderer captures): no glass, no scroll view, which it cannot draw.
    @Entry var noticeStaticRender = false
}

private struct NoticeGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.noticeStaticRender) private var staticRender
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if staticRender {
            content.background(scheme == .dark ? Color(white: 0.2) : Color.white, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 12, y: 5)
        } else if #available(macOS 26.0, iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
        }
    }
}

extension View {
    /// Liquid Glass on macOS 26 and iOS 26, a material before.
    func noticeGlass<S: InsettableShape>(_ shape: S) -> some View { modifier(NoticeGlass(shape: shape)) }
}

private struct AppNoticeButtonStyle: ViewModifier {
    let role: AppNoticeAction.Role
    @Environment(\.colorScheme) private var scheme

    @Environment(\.noticeStaticRender) private var staticRender

    func body(content: Content) -> some View {
        let styled = content.buttonBorderShape(.capsule).controlSize(.regular)
        if staticRender {
            content.buttonStyle(StaticCapsule(role: role, accent: FStyle.accent(scheme), onAccent: FStyle.onAccent(scheme)))
        } else if #available(macOS 26.0, iOS 26.0, *) {
            switch role {
            case .primary: styled.fAccentProminentButton()
            case .secondary: styled.fGlassButton()
            case .destructive: styled.fGlassButton()
            }
        } else {
            switch role {
            case .primary: styled.fAccentProminentButton(glass: false)
            case .secondary: styled.fBorderedButton()
            case .destructive: styled.fBorderedButton().tint(.primary)
            }
        }
    }
}

/// Drawn by SwiftUI itself, for offscreen renders (system buttons do not draw there).
private struct StaticCapsule: ButtonStyle {
    let role: AppNoticeAction.Role
    let accent: Color
    var onAccent: Color = .white

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .textFont(13, weight: .medium)
            .foregroundStyle(role == .primary ? onAccent : Color.primary)
            .padding(.horizontal, 14).frame(minHeight: 30)
            .background(role == .primary ? accent : Color.primary.opacity(0.08), in: Capsule())
    }
}

// MARK: - Card

/// One notice: icon, title, the device it is about, detail, and its buttons. The banner and
/// the inbox use the same card.
public struct AppNoticeCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize
    let notice: AppNotice
    var center: NoticeCenter
    /// Banner: glass background and a close button.
    var banner: Bool
    var more: Int

    public init(notice: AppNotice, center: NoticeCenter = .shared, banner: Bool = false, more: Int = 0) {
        self.notice = notice
        self.center = center
        self.banner = banner
        self.more = more
    }

    public var body: some View {
        let tint = AppNoticeStyle.tint(notice.kind, scheme)
        let busy = center.answering.contains(notice.id)
        let large = banner && textSize.isAccessibilitySize // the words get the whole width, under the icon
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: notice.kind.systemImage)
                    .glyphFont(14, weight: .semibold)
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(0.15), in: Circle())
                if !large { fittingWords }
                Spacer(minLength: 4)
                if banner {
                    if more > 0 {
                        Button { center.inboxPresented = true } label: {
                            Text("+\(more)")
                                .textFont(11, weight: .bold).monospacedDigit()
                                .padding(.horizontal, 7).frame(minHeight: 20)
                                .background(Color.primary.opacity(0.1), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(more) more in notifications")
                    }
                    Button { withAnimation(.snappy) { center.hideNoticeBanner(notice.id) } } label: {
                        Image(systemName: "xmark")
                            .glyphFont(10, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Later. It stays in notifications.")
                    .accessibilityLabel("Later")
                } else {
                    NoticeTime(notice.resolvedAt ?? notice.createdAt)
                        .textFont(11)
                        .foregroundStyle(.secondary)
                }
            }
            if large { fittingWords }
            if notice.state == .pending, !notice.actions.isEmpty {
                // One row when every label fits, else one button per line ("Allow for this session").
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        actionButtons(busy: busy)
                    }
                    VStack(alignment: .trailing, spacing: 8) { actionButtons(busy: busy) }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(banner ? 14 : 12)
        .modifier(CardBackground(banner: banner))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(notice.kind.label). \(notice.title)")
    }

    /// A banner taller than its place (the largest text sizes): its words scroll, its buttons stay on the screen.
    @ViewBuilder private var fittingWords: some View {
        if banner { ViewThatFits(in: .vertical) { words; ScrollView { words } } } else { words }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(notice.title)
                .textFont(13.5, weight: .semibold)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            if !notice.sentence.isEmpty {
                Text(notice.sentence)
                    .textFont(12.5)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let code = notice.code {
                ApprovalCodeText(code)
                    .textFont(17, weight: .semibold, design: .monospaced)
                    .foregroundStyle(.primary)
                    .padding(.top, 4)
            }
            if let error = center.answerErrors[notice.id] {
                Text(error).textFont(12).foregroundStyle(.red)
            }
            if let outcome = notice.outcomeLabel {
                Text(outcome).textFont(12, weight: .medium).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func actionButtons(busy: Bool) -> some View {
        if busy { ProgressView().controlSize(.small) }
        // Destructive first, primary last (trailing), as in system alerts.
        ForEach(AppNoticeAction.displayOrder(notice.actions)) { a in
            Button(a.title) {
                #if os(macOS)
                // A click from the computer helper or a remote desktop viewer answers nothing.
                guard !HelperEventGuard.ignoresCurrentEvent() else { return }
                #endif
                Task { await center.perform(a.id, on: notice.id) }
            }
            .modifier(AppNoticeButtonStyle(role: a.role))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(busy)
        }
    }

    private struct CardBackground: ViewModifier {
        let banner: Bool
        func body(content: Content) -> some View {
            if banner {
                content.noticeGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                content.background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }
}

// MARK: - Bell

/// The bell of the header. The badge counts what waits for an answer.
public struct NoticeInboxButton: View {
    var center: NoticeCenter
    var size: CGFloat

    /// Badge fill: a deep red. White on the system red (#FF3B30) read at 3.5:1, under the 4.5:1
    /// a 10 pt count needs; the iOS accessibility audit (E2E G3) still flagged it at 5.4:1 on
    /// #D70015. On #B00010 it reads at 7.4:1, and the fill still reads as red on light and dark.
    static let badgeFillHex: UInt32 = 0xB00010

    public init(center: NoticeCenter = .shared, size: CGFloat = 14) {
        self.center = center
        self.size = size
    }

    public var body: some View {
        let count = center.needsYouCount
        Button { center.toggleInbox() } label: {
            // The plain bell: the count capsule is the badge. The symbol's own red dot sat under
            // the capsule and lowered the count's contrast.
            Image(systemName: "bell")
                .foregroundStyle(Color.primary)
                .glyphFont(size)
                .symbolEffect(.bounce, value: count)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Notifications")
        .accessibilityLabel("Notifications")
        .accessibilityValue(count > 0 ? "\(count) waiting" : "")
        // The badge draws over the button, outside its label: inside it, the count was a second
        // text element under the button (the button's value already says "1 waiting").
        .overlay(alignment: .topTrailing) {
            if count > 0 {
                Text("\(min(count, 99))")
                    .glyphFont(10, weight: .bold).monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
                    .background(FStyle.hex(NoticeInboxButton.badgeFillHex), in: Capsule())
                    .offset(x: 3, y: -1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - Inbox

/// Pending requests with their buttons, open approvals, then recent notices.
public struct NoticeInbox: View {
    var center: NoticeCenter
    var onClose: (() -> Void)?

    public init(center: NoticeCenter = .shared, onClose: (() -> Void)? = nil) {
        self.center = center
        self.onClose = onClose
    }

    public var body: some View {
        // Requests first, then states (connection).
        let pending = center.pendingNotices.filter { $0.kind != .connection } + center.pendingNotices.filter { $0.kind == .connection }
        let approvals = center.openApprovals
        let recent = center.recentNotices
        let history = Array(center.history.filter { !($0.category.staysOpen && !$0.resolved) }.prefix(30))
        scroller {
            VStack(alignment: .leading, spacing: 16) {
                if pending.isEmpty && approvals.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "checkmark.circle").glyphFont(26).foregroundStyle(.secondary)
                        Text("Nothing needs you").textFont(14, weight: .semibold)
                        Text("Device requests, approvals and connection issues show up here.")
                            .textFont(12.5).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                } else {
                    section("Needs you") {
                        ForEach(pending) { AppNoticeCard(notice: $0, center: center) }
                        ForEach(approvals) { r in
                            NoticeHistoryRow(record: r, center: center)
                                .padding(.horizontal, 8)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }
                if !recent.isEmpty || !history.isEmpty {
                    section("Recent") {
                        ForEach(recent) { AppNoticeCard(notice: $0, center: center) }
                        VStack(spacing: 0) {
                            ForEach(history) { NoticeHistoryRow(record: $0, center: center).padding(.horizontal, 8) }
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    @Environment(\.noticeStaticRender) private var staticRender

    @ViewBuilder private func scroller<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        if staticRender {
            content()
        } else {
            ScrollView { content() }.scrollBounceBehavior(.basedOnSize)
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .textFont(12, weight: .semibold)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }
}

/// The inbox with its title bar: "Notifications", Mark all as read, Close.
public struct NoticeInboxPanel: View {
    var center: NoticeCenter
    var onClose: () -> Void

    public init(center: NoticeCenter = .shared, onClose: @escaping () -> Void) {
        self.center = center
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Notifications").textFont(15, weight: .semibold)
                Spacer()
                Menu {
                    Button("Mark all as read") { center.markAllRead() }.disabled(center.unreadCount == 0)
                    Button("Clear recent", role: .destructive) {
                        center.clearRecentNotices()
                        center.clearHistory()
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("More")
                Button(action: onClose) {
                    Image(systemName: "xmark").glyphFont(11, weight: .semibold).frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 4)
            NoticeInbox(center: center, onClose: onClose)
        }
    }
}

// MARK: - Host

/// Put once over each window, on top of everything. Banner at the top, inbox on demand.
public struct NoticeSurfaceHost: View {
    var center: NoticeCenter
    /// Where the Mac panel opens (under the bell).
    var panelAlignment: Alignment
    var panelInsets: EdgeInsets

    public init(center: NoticeCenter = .shared, panelAlignment: Alignment = .topLeading,
                panelInsets: EdgeInsets = EdgeInsets(top: 46, leading: 80, bottom: 0, trailing: 0)) {
        self.center = center
        self.panelAlignment = panelAlignment
        self.panelInsets = panelInsets
    }

    /// On iPhone and iPad the banner stands under the header: from the top edge it would travel over Back and take its taps.
    private static var arrival: AnyTransition {
        #if os(iOS)
        .offset(y: -10).combined(with: .opacity)
        #else
        .move(edge: .top).combined(with: .opacity)
        #endif
    }

    public var body: some View {
        @Bindable var center = center
        let banners = center.appBook.banners
        ZStack(alignment: .top) {
            #if os(macOS)
            if center.inboxPresented {
                // Click outside closes the panel.
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { center.inboxPresented = false }
                NoticeInboxPanel(center: center) { center.inboxPresented = false }
                    .frame(width: 380)
                    .frame(maxHeight: 540)
                    .fixedSize(horizontal: false, vertical: true)
                    .noticeGlass(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(panelInsets)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: panelAlignment)
                    .transition(.scale(scale: 0.96, anchor: .topLeading).combined(with: .opacity))
            }
            #endif
            if let first = banners.first, !center.inboxPresented {
                AppNoticeCard(notice: first, center: center, banner: true, more: banners.count - 1)
                    .frame(maxWidth: 460)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .id(first.id)
                    .transition(Self.arrival)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(duration: 0.4, bounce: 0.2), value: banners.map(\.id))
        .animation(.snappy(duration: 0.2), value: center.inboxPresented)
        #if os(iOS)
        .sheet(isPresented: $center.inboxPresented) {
            // Opaque grouped list, one round close button (NoticeInboxSheet.swift).
            NoticeInboxSheet(center: center)
        }
        #endif
    }
}
