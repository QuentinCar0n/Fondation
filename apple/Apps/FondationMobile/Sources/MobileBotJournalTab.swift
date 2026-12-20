import FondationKit
import SwiftUI
import UIKit

/// [bots] Journal tab of a bot: the inbox entries waiting or running (a "Webhook" tag on those a
/// webhook sent), then every tool call, newest first (thumbnail, tool, target, decision, result,
/// duration), filtered by turn and paged with `before`. New entries arrive live (`bot.journal`).
struct MobileBotJournalTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var entries: [BotJournalEntry] = []
    @State private var queue: [BotInboxEntry] = []
    @State private var activeInboxId: String?
    /// Inbox entry (one turn) the list is limited to; nil shows every turn.
    @State private var turnFilter: String?
    /// Turns seen in this session, newest first, so the filter keeps them after paging.
    @State private var knownTurns: [String] = []
    @State private var turnStarts: [String: Int64] = [:]
    @State private var loading = false
    /// The last page could not be read: the journal is unknown, not empty.
    @State private var loadFailed = false
    @State private var loaded = false
    @State private var hasMore = false
    /// Bumped by each reload from the top: a page that comes back after a newer reload is dropped.
    @State private var generation = 0
    @Environment(\.colorScheme) private var scheme

    static let pageSize = 50

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: DataMetrics.gridSpacing) {
                if !entries.isEmpty { BotJournalSummaryCard(summary: BotJournalSummary(entries), filtered: turnFilter != nil) }
                if !queue.isEmpty { queueSection }
                HStack(spacing: 10) {
                    Text("Actions").font(DataType.section).foregroundStyle(DataSurface.primary(scheme))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    turnMenu
                }
                .padding(.horizontal, 4)
                if entries.isEmpty {
                    emptyState
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                            MobileBotJournalRow(entry: e, thumbURL: e.hasThumb ? store.botThumbURL(e.id) : nil,
                                                running: e.inboxId == activeInboxId)
                                .overlay(alignment: .top) {
                                    if i > 0 { Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5).padding(.leading, 14) }
                                }
                        }
                        if hasMore {
                            Button { Task { await loadPage(reset: false) } } label: {
                                HStack(spacing: 6) {
                                    if loading { ProgressView() }
                                    Text("Load older actions").font(.scaled(14, weight: .medium))
                                }
                                .foregroundStyle(MStyle.primary)
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(loading)
                            .overlay(alignment: .top) { Rectangle().fill(MStyle.borderSubtle).frame(height: 1) }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
                    .dataCardSurface(scheme)
                }
            }
            .padding(DataMetrics.pageMargin)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(DataSurface.page(scheme))
        .refreshable {
            await loadDetail()
            await loadPage(reset: true)
        }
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
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("Queue").font(DataType.section).foregroundStyle(DataSurface.primary(scheme))
                Text("\(queue.count)").font(.scaled(13).monospacedDigit()).foregroundStyle(MStyle.tertiary)
            }
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(Array(queue.enumerated()), id: \.element.id) { i, entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            MobileBotTag(text: entry.state == .running ? "Running" : "Waiting",
                                         color: entry.state == .running ? FondationPalette.workingBlue : MStyle.muted)
                            Text(MobileBotsData.sourceLabel(entry.source)).font(.scaled(13, weight: .medium)).foregroundStyle(MStyle.muted)
                            if entry.origin == .webhook {
                                MobileBotTag(text: "Webhook", color: FondationPalette.amber)
                                    .accessibilityHint("Sent by a webhook request: each action of this turn needs your OK")
                            }
                            Spacer(minLength: 6)
                            Text(FStyle.relative(entry.createdAt)).font(.scaled(12)).foregroundStyle(MStyle.muted)
                        }
                        Text(Self.firstLine(entry.body)).font(.scaled(15)).foregroundStyle(MStyle.fg).lineLimit(2)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .overlay(alignment: .top) {
                        if i > 0 { Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5).padding(.leading, 14) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
            .dataCardSurface(scheme)
        }
    }

    static func firstLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
    }

    // MARK: Turn filter

    private var turnMenu: some View {
        Menu {
            Picker("Show actions of", selection: $turnFilter) {
                Text("All turns").tag(String?.none)
                ForEach(knownTurns, id: \.self) { id in Text(turnTitle(id)).tag(String?.some(id)) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(turnFilter.map(turnTitle) ?? "All turns").lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.scaled(11, weight: .semibold))
            }
            .font(.scaled(13, weight: .medium))
            .foregroundStyle(MStyle.fg)
            .padding(.horizontal, 12).frame(height: 32)
            .background(Capsule().fill(MStyle.fg.opacity(0.08)))
            .frame(maxWidth: 240, alignment: .trailing)
            .fixedSize(horizontal: true, vertical: false)
        }
        .accessibilityLabel("Show actions of")
        .accessibilityValue(turnFilter.map(turnTitle) ?? "All turns")
    }

    private func turnTitle(_ id: String) -> String {
        if let entry = queue.first(where: { $0.id == id }) {
            let line = Self.firstLine(entry.body)
            return "\(entry.state == .running ? "Current turn" : "Waiting"): \(line.prefix(28))"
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
        let fetched = await store.botJournalPage(bot.id, before: before, limit: Self.pageSize, inboxId: turnFilter)
        // A newer reload owns the list (and `loading`) now.
        guard gen == generation else { return }
        loading = false
        loadFailed = fetched == nil
        let page = fetched ?? []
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
        VStack(spacing: 8) {
            if !loaded {
                ProgressView()
            } else if loadFailed {
                Image(systemName: "exclamationmark.triangle").font(.scaled(26, weight: .light)).foregroundStyle(MStyle.tertiary)
                    .accessibilityHidden(true)
                Text("Can't load the journal").font(.scaled(16, weight: .semibold)).foregroundStyle(MStyle.fg)
                Text("Check that your Mac is awake and Fondation is open.")
                    .font(.scaled(14)).foregroundStyle(MStyle.muted)
                    .multilineTextAlignment(.center).frame(maxWidth: 320)
                Button("Try again") { Task { await loadPage(reset: true) } }
                    .buttonStyle(.bordered).padding(.top, 4)
            } else {
                Image(systemName: "list.bullet.rectangle").font(.scaled(26, weight: .light)).foregroundStyle(MStyle.tertiary)
                    .accessibilityHidden(true)
                Text(turnFilter == nil ? "No actions yet" : "No actions in this turn")
                    .font(.scaled(16, weight: .semibold)).foregroundStyle(MStyle.fg)
                Text("Each time \(bot.name) looks at or acts on the Mac, the action shows here with its decision and result.")
                    .font(.scaled(14)).foregroundStyle(MStyle.muted)
                    .multilineTextAlignment(.center).frame(maxWidth: 320)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 200)
        .dataCardSurface(scheme)
    }
}

/// One journal line: thumbnail, tool and target, then decision, result, duration and time.
struct MobileBotJournalRow: View {
    let entry: BotJournalEntry
    let thumbURL: URL?
    let running: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            MobileBotJournalThumb(url: thumbURL, symbol: BotJournalText.symbol(entry.tool))
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(BotJournalText.action(entry.tool)).font(.scaled(14, weight: .semibold)).foregroundStyle(MStyle.fg)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(Self.timeLabel(entry.createdAt))
                        .font(.scaled(12).monospacedDigit()).foregroundStyle(MStyle.muted)
                }
                let target = Self.targetSummary(entry.target)
                if !target.isEmpty {
                    Text(target).font(.scaled(13)).foregroundStyle(MStyle.muted).lineLimit(2)
                }
                HStack(spacing: 6) {
                    MobileBotTag(text: entry.decision.label, color: MobileBotsData.decisionTint(entry.decision))
                    MobileBotTag(text: entry.outcome.label, color: MobileBotsData.outcomeTint(entry.outcome))
                    Text(FStyle.duration(entry.durationMs)).font(.scaled(12).monospacedDigit()).foregroundStyle(MStyle.muted)
                        .lineLimit(1)
                    if running {
                        Text("Current turn").font(.scaled(12)).foregroundStyle(FondationPalette.workingBlue).lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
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
struct MobileBotJournalThumb: View {
    /// nil: the entry has no thumbnail.
    let url: URL?
    /// The action's symbol, drawn when there is no capture (Wave 2: never an empty frame).
    var symbol: String = "bolt"
    @State private var image: UIImage?
    @Environment(\.colorScheme) private var scheme
    /// Thumbnails already loaded: scrolling back does not fetch them again.
    @MainActor private static let cache = NSCache<NSURL, UIImage>()

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(MStyle.fg.opacity(0.05))
            .frame(width: 64, height: 40)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: url != nil ? "photo" : symbol)
                        .font(.scaled(15, weight: .semibold)).foregroundStyle(DataHue.orange.ink(scheme))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DataHue.orange.wash(scheme))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(MStyle.border, lineWidth: 1))
            .accessibilityHidden(true)
            .task(id: url) {
                guard let url else { return }
                if let hit = Self.cache.object(forKey: url as NSURL) { image = hit; return }
                guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
                      (resp as? HTTPURLResponse)?.statusCode == 200, let loaded = UIImage(data: data) else { return }
                Self.cache.setObject(loaded, forKey: url as NSURL)
                image = loaded
            }
    }
}
