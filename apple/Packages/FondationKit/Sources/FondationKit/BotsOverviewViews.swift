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
                .fill(LinearGradient(colors: [FStyle.accentAuto.opacity(0.92), FStyle.accentAuto], startPoint: .top, endPoint: .bottom))
                .shadow(color: FStyle.accentAuto.opacity(scheme == .dark ? 0.35 : 0.25), radius: w * 0.18, y: w * 0.08)
            HStack(spacing: w * 0.2) {
                Capsule().fill(FStyle.onAccentAuto).frame(width: w * 0.12, height: w * 0.22)
                Capsule().fill(FStyle.onAccentAuto).frame(width: w * 0.12, height: w * 0.22)
            }
            .offset(y: -w * 0.04)
            Capsule().fill(FStyle.onAccentAuto.opacity(0.85)).frame(width: w * 0.26, height: w * 0.06)
                .offset(y: w * 0.2)
        }
        .frame(width: w, height: w * 0.88)
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                Circle().fill(FStyle.accentAuto).frame(width: w * 0.12, height: w * 0.12)
                Rectangle().fill(FStyle.accentAuto).frame(width: max(1.5, w * 0.03), height: w * 0.12)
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
/// At accessibility text sizes the page turns compact: no drawn mark, the headline and the three
/// lines in one plain column (no card, no icons), so "Create a bot" is not pushed off the screen.
/// A host that pins the button itself (the iPhone list, at accessibility sizes) passes
/// `showsButton: false` and draws `BotsCreateButton` in its bottom safe area.
public struct BotsEmptyHero: View {
    let onCreate: () -> Void
    let showsButton: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(showsButton: Bool = true, onCreate: @escaping () -> Void) {
        self.showsButton = showsButton
        self.onCreate = onCreate
    }

    public var body: some View {
        Group {
            if typeSize.isAccessibilitySize { compact } else { regular }
        }
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity)
    }

    private var regular: some View {
        VStack(spacing: 24) {
            BotsHeroMark(size: 148)
                .padding(.top, 8)
            VStack(spacing: 8) {
                headline.textFont(.style(.title2, weight: .bold)).multilineTextAlignment(.center)
                pitch.textFont(.style(.body)).multilineTextAlignment(.center)
            }
            VStack(alignment: .leading, spacing: 14) {
                BotsBenefitRow(symbol: "tray.full.fill", text: Self.benefits[0])
                BotsBenefitRow(symbol: "macwindow", text: Self.benefits[1])
                BotsBenefitRow(symbol: "hand.raised.fill", text: Self.benefits[2])
            }
            .padding(DataMetrics.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dataCardSurface(scheme)
            if showsButton { BotsCreateButton(action: onCreate) }
        }
    }

    /// Accessibility sizes: the mark is decorative and costs a screen, so it goes; the words stay,
    /// leading-aligned in one column, capped at the third accessibility size so the four short
    /// blocks and the button fit together.
    private var compact: some View {
        VStack(alignment: .leading, spacing: 12) {
            headline.textFont(.style(.title3, weight: .bold))
            pitch.textFont(.style(.subheadline))
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Self.benefits, id: \.self) { line in
                    Text(line)
                        .textFont(.style(.footnote))
                        .foregroundStyle(DataSurface.primary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if showsButton { BotsCreateButton(action: onCreate).padding(.top, 4) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }

    private static let benefits = [
        "Takes tasks from you, a schedule or your messages",
        "Uses your Mac's apps the way you would",
        "Asks before any sensitive step",
    ]

    private var headline: some View {
        Text("Put a bot to work")
            .foregroundStyle(DataSurface.primary(scheme))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private var pitch: some View {
        Text("A bot works on your Mac on its own. You stay in control from anywhere.")
            .foregroundStyle(DataSurface.secondary(scheme))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One benefit of a bot on the empty page: a symbol and its line.
struct BotsBenefitRow: View {
    let symbol: String
    let text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .textFont(.style(.subheadline, weight: .semibold))
                .foregroundStyle(.tint)
                .glyphColumn(24)
                .accessibilityHidden(true)
            Text(text)
                .textFont(.style(.subheadline))
                .foregroundStyle(DataSurface.primary(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The prominent "Create a bot" button of the empty state, also pinned by the iPhone list at the
/// bottom of the screen at accessibility text sizes.
public struct BotsCreateButton: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    public init(action: @escaping () -> Void) { self.action = action }

    public var body: some View {
        Button(action: action) {
            // The theme accent with its readable label (white or ink, at least 4.5:1): white on
            // the light dark-mode indigo failed the contrast audit.
            Label("Create a bot", systemImage: "plus")
                .textFont(.style(.body, weight: .semibold))
                .foregroundStyle(FStyle.onAccent(scheme))
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(Capsule().fill(FStyle.accent(scheme)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("fd.bots.create")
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

    /// A run is scheduled: only then does the card show its "Next run" cell.
    var hasNextRun: Bool { digest.nextRunAt != nil }

    var nextText: String {
        guard let at = digest.nextRunAt else { return "Nothing scheduled" }
        let title = digest.nextRunTitle.map { $0.isEmpty ? "Scheduled task" : $0 } ?? "Scheduled task"
        return "\(title), \(BotDayDigest.when(at, now: now))"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5)
            if !hasNextRun {
                // Nothing scheduled: no "Next run" cell repeating "Nothing scheduled" on every
                // card; the last activity takes the whole width.
                meta("Last activity", lastText, symbol: "clock.arrow.circlepath")
            } else if typeSize.isAccessibilitySize {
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
        // and the status texts still reached the accessibility audit as separate elements. No
        // drawn text behind it either: a represented Text was measured clipped once the card
        // lost its "Next run" cell and got shorter (BOT1), as in the activity rows below.
        .accessibilityRepresentation {
            Color.clear.accessibilityElement().accessibilityLabel(spoken)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            BotAvatar(bot: bot, size: 48, needsYou: word.isNeedsYou, ringGap: DataSurface.card(scheme))
            VStack(alignment: .leading, spacing: 4) {
                Text(bot.name)
                    .textFont(.style(.headline))
                    .foregroundStyle(DataSurface.primary(scheme))
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                status
                if let detail {
                    Text(detail).textFont(.style(.footnote)).foregroundStyle(DataSurface.secondary(scheme))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if typeSize.isAccessibilitySize, !channels.isEmpty { channelIcons }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize, !channels.isEmpty { channelIcons }
            Image(systemName: "chevron.right")
                .textFont(.style(.footnote, weight: .semibold))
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
                .textFont(.style(.subheadline, weight: word.isNeedsYou ? .semibold : .medium))
                .foregroundStyle(word.isNeedsYou ? BotStyle.amber : DataSurface.secondary(scheme))
                .fixedSize()
                .botShimmer(word == .working)
            if done, digest.doneCount > 0 {
                Text("· \(digest.doneCount) done today")
                    .textFont(.style(.subheadline))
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
                    .glyphFont(12, weight: .semibold)
                    .foregroundStyle(DataSurface.secondary(scheme))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(DataSurface.inset(scheme)))
            }
        }
    }

    private func meta(_ title: String, _ value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol)
                .textFont(.style(.caption, weight: .medium))
                .foregroundStyle(DataSurface.secondary(scheme))
                .labelStyle(.titleAndIcon)
            Text(value)
                .textFont(.style(.subheadline))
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
        s += ". Last activity: \(lastText)"
        if hasNextRun { s += ". Next run: \(nextText)" }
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
                    .textFont(.style(.title3, weight: .bold))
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
                    .textFont(.style(.subheadline))
                    .foregroundStyle(DataSurface.primary(scheme))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(item.botName) · \(BotJournalText.time(item.at, now: now))")
                    .textFont(.style(.caption))
                    .foregroundStyle(DataSurface.secondary(scheme))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: style.symbol)
                .textFont(.style(.caption, weight: .semibold))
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
