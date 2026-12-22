import SwiftUI

// The status line between the thread and the composer ([THR-1], [IOS-4]): 32 pt, glass, centered.
// "Working · 2m 14s · Running tests", "Needs your OK · git push", "Question for you",
// "Failed · Provider error" with Retry, "View only on this connection". A tap jumps to the end of
// the thread, where the current step or the card is. Stop stays in the composer.

public struct ThreadStatusStrip: View {
    let store: FondationStoreViewModel
    let threadId: String
    let readOnly: Bool
    /// Space under the line when it shows (none when it does not).
    let bottomInset: CGFloat
    let awayFromEnd: Bool
    #if os(iOS)
    @ScaledMetric(relativeTo: .footnote) private var statusSize: CGFloat = 13
    @Environment(\.dynamicTypeSize) private var typeSize
    #else
    private let statusSize: CGFloat = 12
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    public init(store: FondationStoreViewModel, threadId: String, readOnly: Bool = false, bottomInset: CGFloat = 0,
                awayFromEnd: Bool = true) {
        self.store = store
        self.threadId = threadId
        self.readOnly = readOnly
        self.bottomInset = bottomInset
        self.awayFromEnd = awayFromEnd
    }

    private var thread: ThreadSummary? {
        store.shell?.activeThreads.first { $0.id == threadId }
    }

    private var items: [TurnItem] {
        guard let page = store.currentPage, page.thread.id == threadId else { return [] }
        return page.items
    }

    public var body: some View {
        // VoiceOver still hears "Needs your OK" when the card shows and the strip does not.
        let state = ThreadStatusLine.of(thread: thread, items: items, readOnly: readOnly)
        let line = ThreadStatusLine.strip(thread: thread, items: items, readOnly: readOnly,
                                          awayFromEnd: awayFromEnd)?.whenDisconnected(store.isConnected)
        Group {
            if let line {
                content(line)
                    .padding(.bottom, bottomInset)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: line)
        // Said once per change of state, never on each tick of the timer ([CORE-5]).
        .onChange(of: state.map { "\($0.kind.rawValue)|\($0.title)|\($0.detail ?? "")" }) { _, _ in
            guard let state else { return }
            AccessibilityNotification.Announcement(state.announcement).post()
        }
    }

    @ViewBuilder
    private func content(_ line: ThreadStatusLine) -> some View {
        HStack(spacing: 8) {
            Button { jump() } label: {
                HStack(spacing: 6) {
                    mark(line)
                    text(line)
                }
                // 44 pt tall target around the 32 pt capsule (hit region audit, scenario G2).
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(line.kind == .readOnly)
            .accessibilityHint(line.kind == .readOnly ? "" : "Shows the end of the thread")
            #if os(macOS)
            if line.kind == .failed, let retry = retryAction() {
                Button("Retry", action: retry)
                    .buttonStyle(.plain)
                    .font(.system(size: statusSize, weight: .semibold))
                    .foregroundStyle(.tint)
                    .accessibilityIdentifier("fd.thread.statusLine.retry")
            }
            #endif
        }
        .padding(.horizontal, 12)
        #if os(iOS)
        .frame(minHeight: 32)
        .padding(.vertical, typeSize.isAccessibilitySize ? 4 : 0)
        #else
        .frame(height: 32)
        #endif
        // Opaque, not Liquid Glass: the line floats over the scrolling transcript, and on glass its
        // text fell under the contrast minimum whatever its colour (XCUITest audit, scenario G2).
        .background(Capsule().fill(Color(white: scheme == .dark ? 0.15 : 0.96)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(scheme == .dark ? 0.14 : 0.1), lineWidth: 0.5))
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.thread.statusLine")
    }

    @ViewBuilder
    private func mark(_ line: ThreadStatusLine) -> some View {
        switch line.kind {
        case .working where line.stale:
            Circle().fill(Color.secondary).frame(width: 6, height: 6)
        case .working:
            WorkingGlyph(style: AgentThinkingIndicator.style(providerInstanceId: thread?.providerInstanceId ?? ""))
        case .needsApproval, .needsAnswer:
            Circle().fill(FStatus.needsYouColor).frame(width: 7, height: 7)
        case .failed:
            Image(systemName: line.symbol).font(.system(size: statusSize - 1, weight: .semibold)).foregroundStyle(.red)
        case .readOnly:
            Image(systemName: line.symbol).font(.system(size: statusSize - 1)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func text(_ line: ThreadStatusLine) -> some View {
        let titleColor: Color = line.kind.needsYou ? FStatus.needsYouColor : (line.kind == .failed ? .red : (line.stale ? Color.primary.opacity(0.75) : .primary))
        if line.kind == .working, !line.stale, let start = line.startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let elapsed = AgentWorkingRow.format(max(0, Int(ctx.date.timeIntervalSince(start))))
                row(title: line.title, titleColor: titleColor, parts: [elapsed, line.detail].compactMap { $0 })
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(line.announcement)
        } else {
            row(title: line.title, titleColor: titleColor, parts: [line.detail].compactMap { $0 })
                .accessibilityElement(children: .combine)
        }
    }

    private func row(title: String, titleColor: Color, parts: [String]) -> some View {
        HStack(spacing: 0) {
            Text(title).fontWeight(.semibold).foregroundStyle(titleColor).layoutPriority(1)
            ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                Text(" · " + p).foregroundStyle(Color.primary.opacity(0.75)).monospacedDigit() // .secondary failed contrast (G2)
            }
        }
        .font(.system(size: statusSize))
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private func jump() {
        NotificationCenter.default.post(name: .fondationJumpToThreadEnd, object: threadId)
    }

    #if os(macOS)
    /// On iOS only the timeline row offers Retry, including resume after restart.
    private func retryAction() -> (() -> Void)? {
        let items = self.items
        guard let failure = items.last(where: { $0.kind.type == "error" }),
              !TimelineFailureItemRow.handledSince(failure, in: items),
              let prompt = items.last(where: { $0.kind.type == "user_message" && $0.kind.isSteer != true && $0.ordinal < failure.ordinal }),
              let text = prompt.kind.text, !text.isEmpty else { return nil }
        let store = self.store, tid = threadId
        return {
            Task { await store.retryFailedTurn(threadId: tid, fallbackText: text, attachments: prompt.kind.attachments ?? []) }
        }
    }

    #endif
}

/// Small mark of the "Working indicator" setting (Appearance), sized for the status line.
struct WorkingGlyph: View {
    let style: WorkingIndicatorStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Image(systemName: FStatus.working.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            } else {
                TimelineView(.animation(minimumInterval: style == .fondation ? 1.0 / 30 : 1.0 / 12)) { ctx in
                    frame(ctx.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func frame(_ t: Double) -> some View {
        switch style {
        case .claude, .auto:
            let frames = AgentWorkingRow.sparkFrames
            Text(frames[Int(t * 8) % frames.count])
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AgentWorkingRow.claudeOrange)
        case .codex:
            Circle().fill(.primary).frame(width: 6, height: 6).opacity(0.35 + 0.65 * (0.5 + 0.5 * sin(t * 3)))
        case .conductor:
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(.tint).frame(width: 3, height: 3)
                        .opacity(0.3 + 0.7 * max(0, sin(t * 4 - Double(i) * 0.9)))
                }
            }
        case .fondation:
            FondationWorkingMark(t: t, size: 13, color: .primary)
        case .minimal:
            Circle().trim(from: 0, to: 0.7)
                .stroke(.secondary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(width: 10, height: 10)
                .rotationEffect(.degrees(t * 360))
        }
    }
}
