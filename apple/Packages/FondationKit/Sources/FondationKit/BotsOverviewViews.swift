import SwiftUI

// [bots] The Bots overview, shared by iPhone, iPad and the Mac: the drawn mark of the empty state,
// the empty state itself (one headline, three short lines, one "Create a bot" button), the rich
// card of a bot (face, name, status with its dot, channels, last activity, next run) and the quiet
// activity list under the cards. Solid surfaces of the data visual language, no glass: the page
// reads like a health dashboard, calm in light and dark, and every part grows with Dynamic Type.

/// A way a bot receives work, drawn as a small glyph on its card.
public enum BotChannelKind: String, CaseIterable, Sendable, Identifiable {
    case app, schedule, telegram, imessage
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .app: "Fondation"
        case .schedule: "Schedule"
        case .telegram: "Telegram"
        case .imessage: "iMessage"
        }
    }

    public var symbol: String {
        switch self {
        case .app: "bubble.left.fill"
        case .schedule: "calendar"
        case .telegram: "paperplane.fill"
        case .imessage: "message.fill"
        }
    }
}

// MARK: - Drawn mark

/// The mark of the empty state, drawn in code: a bot's rounded face on two quiet orbits, with the
/// three ways work reaches it (a schedule, a message, an approval) as small satellites. Tinted with
/// the app accent, so it follows the theme; decorative, hidden from VoiceOver.
public struct BotsHeroMark: View {
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    public init(size: CGFloat = 148) { self.size = size }

    public var body: some View {
        ZStack {
            Circle().fill(.tint.opacity(scheme == .dark ? 0.12 : 0.07))
            Circle().strokeBorder(.tint.opacity(scheme == .dark ? 0.22 : 0.16), lineWidth: 1)
                .padding(size * 0.14)
            Circle().strokeBorder(.tint.opacity(scheme == .dark ? 0.16 : 0.11), style: StrokeStyle(lineWidth: 1, dash: [2, 5]))
                .padding(size * 0.03)
            face
            satellite("calendar", angle: -150)
            satellite("paperplane.fill", angle: -30)
            satellite("hand.raised.fill", angle: 90)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var face: some View {
        let w = size * 0.4
        return ZStack {
            RoundedRectangle(cornerRadius: w * 0.32, style: .continuous)
                .fill(LinearGradient(colors: [Color.accentColor.opacity(0.92), Color.accentColor], startPoint: .top, endPoint: .bottom))
                .shadow(color: Color.accentColor.opacity(scheme == .dark ? 0.35 : 0.25), radius: w * 0.18, y: w * 0.08)
            HStack(spacing: w * 0.2) {
                Capsule().fill(.white).frame(width: w * 0.12, height: w * 0.22)
                Capsule().fill(.white).frame(width: w * 0.12, height: w * 0.22)
            }
            .offset(y: -w * 0.04)
            Capsule().fill(.white.opacity(0.85)).frame(width: w * 0.26, height: w * 0.06)
                .offset(y: w * 0.2)
        }
        .frame(width: w, height: w * 0.88)
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                Circle().fill(Color.accentColor).frame(width: w * 0.12, height: w * 0.12)
                Rectangle().fill(Color.accentColor).frame(width: max(1.5, w * 0.03), height: w * 0.12)
            }
            .offset(y: -w * 0.22)
        }
    }

    private func satellite(_ symbol: String, angle: Double) -> some View {
        let r = size * 0.36
        let d = size * 0.2
        let a = angle * .pi / 180
        return Image(systemName: symbol)
            .font(.system(size: d * 0.4, weight: .semibold))
            .foregroundStyle(.tint)
            .frame(width: d, height: d)
            .background(Circle().fill(DataSurface.card(scheme)))
            .overlay(Circle().strokeBorder(DataSurface.hairline(scheme), lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0.3 : 0.06), radius: 6, y: 2)
            .offset(x: r * cos(a), y: r * sin(a))
    }
}

// MARK: - Empty state

/// No bot yet: the drawn mark, one headline, three short benefits and one prominent button.
public struct BotsEmptyHero: View {
    let onCreate: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(onCreate: @escaping () -> Void) { self.onCreate = onCreate }

    public var body: some View {
        VStack(spacing: 24) {
            BotsHeroMark(size: typeSize.isAccessibilitySize ? 120 : 148)
                .padding(.top, 8)
            VStack(spacing: 8) {
                Text("Put a bot to work")
                    .font(.system(.title2, weight: .bold))
                    .foregroundStyle(DataSurface.primary(scheme))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text("A bot works on your Mac on its own. You stay in control from anywhere.")
                    .font(.system(.body))
                    .foregroundStyle(DataSurface.secondary(scheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 14) {
                benefit("tray.full.fill", "Takes tasks from you, a schedule or your messages")
                benefit("macwindow", "Uses your Mac's apps the way you would")
                benefit("hand.raised.fill", "Asks before any sensitive step")
            }
            .padding(DataMetrics.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dataCardSurface(scheme)
            Button(action: onCreate) {
                // The theme accent with its readable label (white or ink, at least 4.5:1): white on
                // the light dark-mode indigo failed the contrast audit.
                Label("Create a bot", systemImage: "plus")
                    .font(.system(.body, weight: .semibold))
                    .foregroundStyle(FStyle.onAccent(scheme))
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(Capsule().fill(FStyle.accent(scheme)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("fd.bots.create")
        }
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity)
    }

    private func benefit(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(.subheadline, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(.subheadline))
                .foregroundStyle(DataSurface.primary(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Bot card

/// One bot as a rich card: face, name, status with a small dot (Live, Working, Needs you, Paused),
/// the channels it listens on, its last activity and its next scheduled run.
public struct BotOverviewCard: View {
    let bot: Bot
    let word: BotStatusWord
    let digest: BotDayDigest
    let channels: [BotChannelKind]
    let detail: String?
    let now: Date
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(bot: Bot, word: BotStatusWord, digest: BotDayDigest, channels: [BotChannelKind],
                detail: String? = nil, now: Date = Date()) {
        self.bot = bot
        self.word = word
        self.digest = digest
        self.channels = channels
        self.detail = detail
        self.now = now
    }

    /// "Live" for a bot that is on and waiting for work: the overview speaks of the bot, not of a turn.
    public static func statusText(_ word: BotStatusWord) -> String {
        switch word {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .sleeping: "Live"
        case .paused: "Paused"
        }
    }

    private var dot: Color {
        switch word {
        case .needsYou: BotStyle.amber
        case .working: DataHue.orange.mark(scheme)
        case .sleeping: DataHue.green.mark(scheme)
        case .paused: DataHue.graphite.mark(scheme)
        }
    }

    private var lastEvent: BotDayDigest.Event? {
        digest.events.filter(\.past).max { $0.at < $1.at }
    }

    var lastText: String {
        guard let e = lastEvent else { return "No activity yet" }
        return "\(e.title), \(BotJournalText.time(e.at, now: now))"
    }

    var nextText: String {
        guard let at = digest.nextRunAt else { return "Nothing scheduled" }
        let title = digest.nextRunTitle.map { $0.isEmpty ? "Scheduled task" : $0 } ?? "Scheduled task"
        return "\(title), \(BotDayDigest.when(at, now: now))"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    meta("Last activity", lastText, symbol: "clock.arrow.circlepath")
                    meta("Next run", nextText, symbol: "calendar")
                }
            } else {
                HStack(alignment: .top, spacing: 16) {
                    meta("Last activity", lastText, symbol: "clock.arrow.circlepath")
                    meta("Next run", nextText, symbol: "calendar")
                }
            }
        }
        .padding(DataMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dataCardSurface(scheme)
        .contentShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        // One element in place of the drawn card: with `children: .ignore` alone, the emoji badge
        // and the status texts still reached the accessibility audit as separate elements.
        .accessibilityRepresentation { Text(spoken) }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            BotAvatar(bot: bot, size: 48, needsYou: word.isNeedsYou, ringGap: DataSurface.card(scheme))
            VStack(alignment: .leading, spacing: 4) {
                Text(bot.name)
                    .font(.system(.headline))
                    .foregroundStyle(DataSurface.primary(scheme))
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                status
                if let detail {
                    Text(detail).font(.system(.footnote)).foregroundStyle(DataSurface.secondary(scheme))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if typeSize.isAccessibilitySize, !channels.isEmpty { channelIcons }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize, !channels.isEmpty { channelIcons }
            Image(systemName: "chevron.right")
                .font(.system(.footnote, weight: .semibold))
                .foregroundStyle(DataSurface.tertiary(scheme))
        }
    }

    /// The status word, then "· 2 done today" when it fits on the line; never cut in the middle.
    private var status: some View {
        ViewThatFits(in: .horizontal) {
            statusLine(done: true)
            statusLine(done: false)
        }
    }

    private func statusLine(done: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(dot).frame(width: 7, height: 7)
            Text(Self.statusText(word))
                .font(.system(.subheadline, weight: word.isNeedsYou ? .semibold : .medium))
                .foregroundStyle(word.isNeedsYou ? BotStyle.amber : DataSurface.secondary(scheme))
                .fixedSize()
                .botShimmer(word == .working)
            if done, digest.doneCount > 0 {
                Text("· \(digest.doneCount) done today")
                    .font(.system(.subheadline))
                    .foregroundStyle(DataSurface.secondary(scheme))
                    .fixedSize()
                    .monospacedDigit()
            }
        }
    }

    private var channelIcons: some View {
        HStack(spacing: 6) {
            ForEach(channels) { c in
                // A fixed size: the glyph sits in a fixed 26 pt disc and the card says the channels
                // in words to VoiceOver; at accessibility sizes a scaled glyph spilled out of the disc.
                Image(systemName: c.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DataSurface.secondary(scheme))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(DataSurface.inset(scheme)))
            }
        }
    }

    private func meta(_ title: String, _ value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol)
                .font(.system(.caption, weight: .medium))
                .foregroundStyle(DataSurface.secondary(scheme))
                .labelStyle(.titleAndIcon)
            Text(value)
                .font(.system(.subheadline))
                .foregroundStyle(DataSurface.primary(scheme))
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var spoken: String {
        var s = "\(bot.name), \(Self.statusText(word))"
        if digest.doneCount > 0 { s += ", \(digest.doneCount) done today" }
        if let detail { s += ", \(detail)" }
        if !channels.isEmpty { s += ". Listens on " + channels.map(\.title).joined(separator: ", ") }
        s += ". Last activity: \(lastText). Next run: \(nextText)"
        return s
    }
}

// MARK: - Activity

/// One line of the quiet activity list under the cards.
public struct BotActivityItem: Identifiable, Sendable {
    public let id: String
    public let botId: String
    public let botName: String
    public let avatar: String
    public let title: String
    public let at: Int64
    public let kind: BotDayDigest.Event.Kind

    public init(botId: String, botName: String, avatar: String, event: BotDayDigest.Event) {
        id = "\(botId):\(event.id)"
        self.botId = botId
        self.botName = botName
        self.avatar = avatar
        title = event.title
        at = event.at
        kind = event.kind
    }

    /// The newest past events of every bot, newest first.
    public static func recent(_ bots: [(bot: Bot, digest: BotDayDigest)], limit: Int = 5) -> [BotActivityItem] {
        bots.flatMap { pair in
            pair.digest.events.filter(\.past).map { BotActivityItem(botId: pair.bot.id, botName: pair.bot.name, avatar: pair.bot.avatar, event: $0) }
        }
        .sorted { $0.at > $1.at }
        .prefix(limit)
        .map { $0 }
    }
}

/// The last things the bots did, newest first, in one quiet card. Hidden when nothing happened.
public struct BotsActivityList: View {
    let items: [BotActivityItem]
    let now: Date
    @Environment(\.colorScheme) private var scheme

    public init(items: [BotActivityItem], now: Date = Date()) {
        self.items = items
        self.now = now
    }

    public var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Activity")
                    .font(.system(.title3, weight: .bold))
                    .foregroundStyle(DataSurface.primary(scheme))
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        if i > 0 {
                            Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5).padding(.leading, 52)
                        }
                        row(item)
                    }
                }
                .dataCardSurface(scheme)
            }
        }
    }

    private func row(_ item: BotActivityItem) -> some View {
        let style = BotDayTimelineCard.style(item.kind)
        return HStack(spacing: 12) {
            BotAvatar(botId: item.botId, avatar: item.avatar, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(.subheadline))
                    .foregroundStyle(DataSurface.primary(scheme))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(item.botName) · \(BotJournalText.time(item.at, now: now))")
                    .font(.system(.caption))
                    .foregroundStyle(DataSurface.secondary(scheme))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: style.symbol)
                .font(.system(.caption, weight: .semibold))
                .foregroundStyle(style.hue.ink(scheme))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        // One element and no drawn text behind it: with `.combine` or `.ignore` the title, the
        // time and the avatar's emoji still reached the accessibility audit as separate texts, and
        // a represented Text was measured clipped in the short row (BOT1).
        .accessibilityRepresentation {
            Color.clear.accessibilityElement().accessibilityLabel("\(item.title), \(item.botName) · \(BotJournalText.time(item.at, now: now))")
        }
    }
}
