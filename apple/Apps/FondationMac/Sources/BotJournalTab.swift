import AppKit
import FondationKit
import SwiftUI

/// Journal tab of a bot: the inbox entries waiting or running, then every tool call, newest
/// first (thumbnail, tool, target, decision, result, duration), filtered by turn and paged with
/// `before`. New entries arrive live (`bot.journal`, `botLatestJournal`).
struct BotJournalTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Environment(\.colorScheme) private var scheme
    @State private var entries: [BotJournalEntry] = []
    @State private var queue: [BotInboxEntry] = []
    @State private var activeInboxId: String?
    /// Inbox entry (one turn) the list is limited to; nil shows every turn.
    @State private var turnFilter: String?
    /// Turns seen in this session, newest first, so the filter keeps them after paging.
    @State private var knownTurns: [String] = []
    @State private var turnStarts: [String: Int64] = [:]
    @State private var loading = false
    @State private var loaded = false
    @State private var hasMore = false
    /// Bumped by each reload from the top: a page that comes back after a newer reload (the
    /// filter changed meanwhile) is dropped.
    @State private var generation = 0

    static let pageSize = 50

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !entries.isEmpty {
                    BotJournalSummaryCard(summary: BotJournalSummary(entries), filtered: turnFilter != nil).padding(.bottom, 20)
                }
                if !queue.isEmpty { queueSection.padding(.bottom, 20) }
                HStack(spacing: 10) {
                    Text("Actions").font(DataType.section).foregroundStyle(DataSurface.primary(scheme))
                    Spacer()
                    turnMenu
                }
                .padding(.bottom, 8)
                if entries.isEmpty {
                    emptyState
                } else {
                    // The actions on one solid card, hairlines between rows (data visual language).
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                            if i > 0 { Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5) }
                            BotJournalRow(entry: e, thumbURL: e.hasThumb ? store.botThumbURL(e.id) : nil,
                                          running: e.inboxId == activeInboxId)
                        }
                    }
                    .padding(.horizontal, 14)
                    .dataCardSurface(scheme)
                    if hasMore {
                        Button { Task { await loadPage(reset: false) } } label: {
                            HStack(spacing: 6) {
                                if loading { ProgressView().controlSize(.small) }
                                Text("Load older actions").font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(FStyle.fgMuted(scheme))
                            .frame(maxWidth: .infinity).frame(height: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(loading)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(DataSurface.page(scheme))
        .scrollIndicators(.automatic)
        .task(id: bot.id) {
            await loadDetail()
            await loadPage(reset: true)
        }
        .onChange(of: turnFilter) { _, _ in Task { await loadPage(reset: true) } }
        .onChange(of: store.botLatestJournal[bot.id]) { _, e in
            guard let e, !entries.contains(where: { $0.id == e.id }) else { return }
            note(e)
            if turnFilter == nil || turnFilter == e.inboxId { entries.insert(e, at: 0) }
        }
        .onChange(of: bot.status) { _, _ in Task { await loadDetail() } }
        // An entry queued while the bot works changes the count only.
        .onChange(of: bot.pending) { _, _ in Task { await loadDetail() } }
    }

    // MARK: Queue

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Queue").font(DataType.section).foregroundStyle(DataSurface.primary(scheme))
                Text("\(queue.count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(FStyle.textMuted(scheme))
            }
            .padding(.bottom, 8)
            ForEach(queue) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    BotTag(text: entry.state == .running ? "Running" : "Waiting",
                           color: entry.state == .running ? FondationPalette.workingBlue : FStyle.textMuted(scheme))
                    Text(entry.source.label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                    if entry.origin == .webhook {
                        BotTag(text: "Webhook", color: FondationPalette.amber)
                            .help("Sent by a webhook request: each action of this turn needs your OK")
                    }
                    Text(Self.firstLine(entry.body)).font(.system(size: 13)).foregroundStyle(FStyle.text(scheme)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(FStyle.relative(entry.createdAt)).font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                }
                .padding(.vertical, 7)
                Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
            }
        }
    }

    static func firstLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
    }

    // MARK: Turn filter

    private var turnMenu: some View {
        Menu {
            Button { turnFilter = nil } label: {
                if turnFilter == nil { Label("All turns", systemImage: "checkmark") } else { Text("All turns") }
            }
            if !knownTurns.isEmpty { Divider() }
            ForEach(knownTurns, id: \.self) { id in
                Button { turnFilter = id } label: {
                    if turnFilter == id { Label(turnTitle(id), systemImage: "checkmark") } else { Text(turnTitle(id)) }
                }
            }
        } label: {
            SDropdownLabel(text: turnFilter.map(turnTitle) ?? "All turns", width: 220)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Show actions of")
    }

    private func turnTitle(_ id: String) -> String {
        if let entry = queue.first(where: { $0.id == id }) {
            let line = Self.firstLine(entry.body)
            return "\(entry.state == .running ? "Current turn" : "Waiting"): \(line.prefix(40))"
        }
        if let start = turnStarts[id] {
            let date = Date(timeIntervalSince1970: TimeInterval(start) / 1000)
            return "Turn of \(date.formatted(date: .abbreviated, time: .shortened))"
        }
        return "Turn \(id.suffix(6))"
    }

    private func note(_ e: BotJournalEntry) {
        if !knownTurns.contains(e.inboxId) {
            // Newest turn first; an entry of an older page goes after the ones seen.
            if let first = entries.first, e.createdAt >= first.createdAt { knownTurns.insert(e.inboxId, at: 0) } else { knownTurns.append(e.inboxId) }
        }
        turnStarts[e.inboxId] = min(turnStarts[e.inboxId] ?? .max, e.createdAt)
    }

    // MARK: Loading

    private func loadDetail() async {
        guard let detail = await store.botDetail(bot.id) else { return }
        queue = detail.pending
        activeInboxId = detail.active?.inboxId
        if let id = activeInboxId, !knownTurns.contains(id) { knownTurns.insert(id, at: 0) }
    }

    private func loadPage(reset: Bool) async {
        if loading && !reset { return }
        if reset { generation += 1 }
        let gen = generation
        loading = true
        let before = reset ? nil : entries.last?.createdAt
        let page = await store.botJournal(bot.id, before: before, limit: Self.pageSize, inboxId: turnFilter)
        // A newer reload owns the list (and `loading`) now.
        guard gen == generation else { return }
        loading = false
        if reset { entries = [] }
        for e in page where !entries.contains(where: { $0.id == e.id }) {
            entries.append(e)
            note(e)
        }
        hasMore = page.count == Self.pageSize
        loaded = true
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 6) {
            if !loaded {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "list.bullet.rectangle").font(.system(size: 24, weight: .light)).foregroundStyle(FStyle.textDim(scheme))
                Text(turnFilter == nil ? "No actions yet" : "No actions in this turn")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                Text("Each time \(bot.name) looks at or acts on the Mac, the action shows here with its decision and result.")
                    .font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                    .multilineTextAlignment(.center).frame(maxWidth: 380)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 180)
    }
}

/// One journal line: thumbnail, tool and target, then decision, result, duration and time.
struct BotJournalRow: View {
    let entry: BotJournalEntry
    let thumbURL: URL?
    let running: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            BotJournalThumb(url: thumbURL, symbol: BotJournalText.symbol(entry.tool))
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(BotJournalText.action(entry.tool)).font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.fg(scheme))
                    Text(Self.targetSummary(entry.target)).font(.system(size: 12.5)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(Self.timeLabel(entry.createdAt))
                        .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(FStyle.textMuted(scheme))
                }
                HStack(spacing: 6) {
                    BotTag(text: entry.decision.label, color: entry.decision.tint(scheme))
                    BotTag(text: entry.outcome.label, color: entry.outcome.tint(scheme))
                    Text(FStyle.duration(entry.durationMs)).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(FStyle.textMuted(scheme))
                    if running {
                        Text("Current turn").font(.system(size: 11.5)).foregroundStyle(FondationPalette.workingBlue)
                    }
                }
            }
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    /// Time of the action, with the day when it is not today.
    static func timeLabel(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        return Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Readable target: app, element, point or path. Never typed text (the daemon keeps only a
    /// character count).
    static func targetSummary(_ t: BotJSONValue) -> String {
        func str(_ k: String) -> String? {
            switch t[k] {
            case .string(let s)? where !s.isEmpty: s
            case .number(let n)?: n == n.rounded() ? String(Int(n)) : String(format: "%.1f", n)
            default: nil
            }
        }
        var parts: [String] = []
        if let app = str("app") ?? str("bundleId") { parts.append(BotAppName.displayName(app)) }
        if let title = str("title") { parts.append("\u{201C}\(title)\u{201D}") }
        if let role = str("role") { parts.append(role) }
        if let el = str("elementId"), str("title") == nil { parts.append("element \(el)") }
        if let fx = str("fromX"), let fy = str("fromY"), let tx = str("toX"), let ty = str("toY") {
            parts.append("from \(fx), \(fy) to \(tx), \(ty)")
        } else if let x = str("x"), let y = str("y") {
            parts.append("at \(x), \(y)")
        }
        if let keys = str("keys") { parts.append(keys) }
        if let path = str("path") { parts.append(path) }
        if let chars = str("chars") { parts.append(chars == "1" ? "1 character" : "\(chars) characters") }
        if let w = str("windowId") { parts.append("window \(w)") }
        return parts.joined(separator: " · ")
    }
}

/// Journal thumbnail (`/api/bots/journal/{entry}/thumb`), a placeholder when there is none.
struct BotJournalThumb: View {
    @Environment(\.colorScheme) private var scheme
    /// nil: the entry has no thumbnail.
    let url: URL?
    /// The action's symbol, drawn when there is no capture (Wave 2: never an empty frame).
    var symbol: String = "bolt"
    @State private var image: NSImage?
    /// Thumbnails already loaded: scrolling back does not fetch them again.
    private static let cache = NSCache<NSURL, NSImage>()

    var body: some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(FStyle.fg(scheme).opacity(0.05))
            .frame(width: 72, height: 45)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    // No capture for this action (reads, keys): its symbol on the activity wash.
                    Image(systemName: url != nil ? "photo" : symbol)
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(DataHue.orange.ink(scheme))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DataHue.orange.wash(scheme))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(FStyle.border(scheme), lineWidth: 1))
            .accessibilityHidden(true)
            .task(id: url) {
                guard let url else { return }
                if let hit = Self.cache.object(forKey: url as NSURL) { image = hit; return }
                guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
                      (resp as? HTTPURLResponse)?.statusCode == 200, let loaded = NSImage(data: data) else { return }
                Self.cache.setObject(loaded, forKey: url as NSURL)
                image = loaded
            }
    }
}

// MARK: - Labels and colors

extension BotJournalDecision {
    func tint(_ scheme: ColorScheme) -> Color {
        switch self {
        case .auto: FStyle.textMuted(scheme)
        case .approvedOnce, .approvedSession: FondationPalette.doneGreen
        case .denied, .blocked: FondationPalette.diffRed
        case .timeout: FondationPalette.amber
        case .unknown: FStyle.textMuted(scheme)
        }
    }
}

extension BotJournalOutcome {
    func tint(_ scheme: ColorScheme) -> Color {
        switch self {
        case .ok: FondationPalette.doneGreen
        case .error, .stopped: FondationPalette.diffRed
        case .screenLocked, .screenBusy: FondationPalette.amber
        case .userTookControl: FondationPalette.terracotta
        case .unknown: FStyle.textMuted(scheme)
        }
    }
}

extension BotInboxSource {
    var label: String {
        switch self {
        case .app: "From you"
        case .schedule: "Scheduled task"
        case .bot: "From a bot"
        case .imessage: "iMessage"
        case .telegram: "Telegram"
        case .unknown(let raw): raw.isEmpty ? "Unknown" : raw
        }
    }
}
