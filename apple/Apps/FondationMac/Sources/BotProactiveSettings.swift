import AppKit
import FondationKit
import SwiftUI

/// "Proactive" section of a bot's Settings (docs/bots/SPEC.md 13.1): the switch, how often it
/// checks in, quiet hours, what it looks at, standing instructions, where it writes, and the
/// morning and evening briefings. Each change goes to `PUT /api/bots/{id}/proactive` at once,
/// one after the other; the instructions on Save.
struct BotProactiveSettingsSection: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Environment(\.colorScheme) private var scheme
    @State private var settings: BotProactiveSettings?
    @State private var failed = false
    @State private var instructions = ""
    @State private var saving: Task<Void, Never>?
    @Environment(\.botQuietFooters) private var quiet

    static let intervals: [(Int, String)] = [(15, "Every 15 min"), (30, "Every 30 min"), (60, "Every hour"),
                                             (120, "Every 2 hours"), (240, "Every 4 hours")]

    var body: some View {
        SSection(quiet ? "" : "Proactive", subtitle: quiet ? "" : "The bot checks in on its own and writes only when something deserves you. Checks with nothing to say stay quiet.") {
            if let settings {
                content(settings)
            } else if failed {
                SBlock {
                    HStack(spacing: 8) {
                        Text("Could not read the proactive settings").font(.system(size: 12.5)).foregroundStyle(FondationPalette.diffRed)
                        SSmallButton("Try again") { Task { await load() } }
                    }
                }
            } else {
                SBlock { ProgressView().controlSize(.small) }
            }
        }
        .task(id: bot.id) { await load() }
    }

    @ViewBuilder
    private func content(_ s: BotProactiveSettings) -> some View {
        SRow(quiet ? "Check in on its own" : "Proactive", s.enabled ? "On. \(bot.name) checks in \(Self.intervalText(s.heartbeatMinutes))." : "Off. The bot only answers what it receives.") {
            SSwitch(isOn: bind(\.enabled), label: "Proactive")
        }
        if s.enabled {
            SRow("Check in", "A quiet check costs one short turn.") {
                SIntPicker(value: bind(\.heartbeatMinutes), options: Self.options(for: s.heartbeatMinutes), width: 150, label: "Check in")
            }
            SRow("Quiet hours", s.quietHours.enabled ? "No check and no message from \(s.quietHours.start) to \(s.quietHours.end)." : "The bot may write at any hour.") {
                HStack(spacing: 8) {
                    if s.quietHours.enabled {
                        STimeField(minutes: timeBinding(\.quietHours.start))
                        Text("to").font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                        STimeField(minutes: timeBinding(\.quietHours.end))
                    }
                    SSwitch(isOn: bind(\.quietHours.enabled), label: "Quiet hours")
                }
            }
            SStackRow("Standing instructions", "Read at every check: what matters to you, what never to bother you with.") {
                STextArea(placeholder: "Tell me when a client mail waits more than 2 hours. Never about newsletters.", text: $instructions, height: 96, label: "Standing instructions")
                HStack(spacing: 8) {
                    Text("\(instructions.count) / 4000").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(instructions.count > 4000 ? FondationPalette.diffRed : FStyle.textMuted(scheme))
                    Spacer()
                    if instructions != s.instructions { SSmallButton("Revert") { instructions = s.instructions } }
                    SSmallButton("Save instructions", prominent: instructions != s.instructions) {
                        var next = s
                        next.instructions = instructions
                        save(next)
                    }
                    .disabled(instructions == s.instructions || instructions.count > 4000)
                }
            }
            SRow("Writes to", deliveryDetail(s.delivery)) {
                SPicker(value: Binding(get: { s.delivery.rawValue }, set: { v in
                    var next = s
                    next.delivery = BotProactiveDelivery(rawValue: v) ?? .app
                    save(next)
                }), options: BotProactiveDelivery.allCases.map { ($0.rawValue, $0.label) }, width: 160, label: "Writes to")
            }
        }
        // Outside the switch: Mail & Calendar is also what lets the bot read them when asked (13.9).
        SStackRow("Looks at", "What the bot may read, and reviews at each check.") {
            VStack(spacing: 0) {
                ForEach(Array(BotProactiveSource.allCases.enumerated()), id: \.element) { i, src in
                    HStack(spacing: 12) {
                        TodayTile(symbol: src.symbol, tint: BotProactiveStyle.blue, size: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(src.label).font(.system(size: 13, weight: .medium)).foregroundStyle(SettingsColors.strong(scheme))
                            Text(src.detail).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                        }
                        Spacer()
                        SSwitch(isOn: sourceBinding(src), label: src.label)
                    }
                    .padding(.vertical, 8)
                    if src == .mailCalendar && s.sources.contains(.mailCalendar) {
                        BotLocalDataAccess(store: store).padding(.leading, 38).padding(.bottom, 8)
                    }
                    if i < BotProactiveSource.allCases.count - 1 {
                        Rectangle().fill(FStyle.divider(scheme)).frame(height: 1).padding(.leading, 38)
                    }
                }
            }
        }
        SRow("Morning briefing", s.briefings.morning.enabled ? "Today's plan, mail to answer and conflicts, at \(s.briefings.morning.time)." : "A short plan of the day, once a day.") {
            HStack(spacing: 8) {
                if s.briefings.morning.enabled { STimeField(minutes: timeBinding(\.briefings.morning.time)) }
                SSwitch(isOn: bind(\.briefings.morning.enabled), label: "Morning briefing")
            }
        }
        SRow("Evening briefing", s.briefings.evening.enabled ? "What got done and what waits for tomorrow, at \(s.briefings.evening.time)." : "A short wrap-up of the day.") {
            HStack(spacing: 8) {
                if s.briefings.evening.enabled { STimeField(minutes: timeBinding(\.briefings.evening.time)) }
                SSwitch(isOn: bind(\.briefings.evening.enabled), label: "Evening briefing")
            }
        }
    }

    private func deliveryDetail(_ d: BotProactiveDelivery) -> String {
        switch d {
        case .app: "Messages appear in the conversation and as a notification."
        case .imessage: "Also sent on iMessage to the first allowed handle (set it up in Channels)."
        case .telegram: "Also sent on Telegram to the first allowed account (set it up in Channels)."
        }
    }

    static func intervalText(_ m: Int) -> String { BotProactiveText.interval(m) }

    /// The usual choices, plus the stored value when it is another one (set through the API).
    static func options(for current: Int) -> [(Int, String)] {
        intervals.contains { $0.0 == current } ? intervals : (intervals + [(current, "Every \(intervalText(current).dropFirst(6))")]).sorted { $0.0 < $1.0 }
    }

    // MARK: Bindings

    private func bind<V>(_ kp: WritableKeyPath<BotProactiveSettings, V>) -> Binding<V> {
        Binding(get: { settings![keyPath: kp] }, set: { v in
            guard var next = settings else { return }
            next[keyPath: kp] = v
            save(next)
        })
    }

    private func timeBinding(_ kp: WritableKeyPath<BotProactiveSettings, String>) -> Binding<Int> {
        Binding(get: { Self.minutes(settings?[keyPath: kp] ?? "08:00") }, set: { m in
            guard var next = settings else { return }
            next[keyPath: kp] = String(format: "%02d:%02d", m / 60, m % 60)
            save(next)
        })
    }

    private func sourceBinding(_ src: BotProactiveSource) -> Binding<Bool> {
        Binding(get: { settings?.sources.contains(src) ?? false }, set: { on in
            guard var next = settings else { return }
            next.sources.removeAll { $0 == src }
            if on { next.sources = BotProactiveSource.allCases.filter { $0 == src || next.sources.contains($0) } }
            save(next)
        })
    }

    static func minutes(_ hhmm: String) -> Int {
        let p = hhmm.split(separator: ":").compactMap { Int($0) }
        return p.count == 2 ? p[0] * 60 + p[1] : 8 * 60
    }

    // MARK: Load and save

    private func load() async {
        failed = false
        if let s = await store.botProactiveSettings(bot.id) {
            settings = s
            instructions = s.instructions
        } else {
            failed = true
        }
    }

    /// Shown at once, then saved after the previous save; a refusal puts back what the daemon has.
    private func save(_ next: BotProactiveSettings) {
        let previous = saving
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { settings = next }
        saving = Task {
            await previous?.value
            switch await store.saveBotProactiveSettings(bot.id, next) {
            case .success(let saved):
                if settings == next { settings = saved }
                if next.instructions == instructions { instructions = saved.instructions }
            case .failure(let e):
                BotSettingsTab.toastError("Could not save the proactive settings", e.message)
                await load()
            }
            await BotProactiveStore.shared.refresh(bot.id, store: store)
        }
    }
}

/// `USER.md` editor in the Memory section (SPEC 13.5): what the bot knows about the user, read at
/// every turn like MEMORY.md, saved over the version that was read.
struct BotUserFileEditor: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Environment(\.colorScheme) private var scheme
    @State private var text = ""
    @State private var saved: String?
    @State private var etag: String?
    @State private var failed = false
    @State private var conflict = false

    var body: some View {
        SBlock {
            HStack(spacing: 6) {
                Text("USER.md").font(.system(size: 13, weight: .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Text("About you: preferences, people, habits. Accepted suggestions from Today land in MEMORY.md.")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
            }
            if failed {
                HStack(spacing: 8) {
                    Text("Could not read USER.md").font(.system(size: 12.5)).foregroundStyle(FondationPalette.diffRed)
                    SSmallButton("Try again") { Task { await load() } }
                }
            } else if saved == nil {
                ProgressView().controlSize(.small)
            } else {
                if conflict {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(FondationPalette.amber)
                        Text("USER.md changed while you were editing").font(.system(size: 12.5)).foregroundStyle(FStyle.textStrong(scheme))
                        Spacer()
                        SSmallButton("Reload") { Task { await load() } }
                        SSmallButton("Overwrite", prominent: true) { save(overwrite: true) }
                    }
                }
                STextArea(placeholder: "I prefer meetings after 10:00. My partner is Léa.", text: $text, height: 140, label: "USER.md")
                    .font(.system(size: 12.5, design: .monospaced))
                HStack(spacing: 8) {
                    Text("\(text.utf8.count.formatted()) bytes").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(FStyle.textMuted(scheme))
                    Spacer()
                    SSmallButton("Reload") { Task { await load() } }
                    SSmallButton("Save", prominent: text != saved && !conflict) { save(overwrite: false) }
                        .disabled(text == saved || conflict)
                }
            }
        }
        .task(id: bot.id) { await load() }
    }

    private func load() async {
        failed = false
        if let file = await store.botUserFile(bot.id) {
            text = file.text
            saved = file.text
            etag = file.etag
            conflict = false
        } else {
            failed = true
        }
    }

    private func save(overwrite: Bool) {
        let value = text
        Task {
            switch await store.saveBotUserFile(bot.id, value, ifMatch: overwrite ? nil : etag) {
            case .saved(let tag):
                saved = value
                conflict = false
                etag = tag ?? BotMemoryFile.etag(for: value)
                _ = ToastCenter.shared.show(.success, "USER.md saved")
            case .conflict:
                conflict = true
            case .failed(let msg):
                BotSettingsTab.toastError("Could not save USER.md", msg)
            }
        }
    }
}

/// Under "Mail & Calendar": can the helper read Mail, the calendars and reminders on this Mac,
/// with Allow (the Calendars and Reminders prompts) and the System Settings pages to open.
struct BotLocalDataAccess: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.colorScheme) private var scheme
    @State private var status: BotLocalDataStatus?
    @State private var asking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let status {
                ForEach(status.lines, id: \.label) { line in
                    HStack(spacing: 6) {
                        Image(systemName: line.ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .font(.system(size: 11.5))
                            .foregroundStyle(line.ok ? BotProactiveStyle.green : BotProactiveStyle.amber)
                        Text(line.label).font(.system(size: 12, weight: .medium)).foregroundStyle(SettingsColors.strong(scheme))
                        Text(line.detail).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                    }
                    .accessibilityElement(children: .combine)
                }
                if !status.allGranted && status.helper == "ok" {
                    HStack(spacing: 8) {
                        if status.canAsk {
                            SSmallButton(asking ? "Asking…" : "Allow Calendars and Reminders", prominent: true) { ask() }
                                .disabled(asking)
                        }
                        if status.mail == "full_disk_access" {
                            SSmallButton("Open Full Disk Access") { Self.open("Privacy_AllFiles") }
                        }
                        if ["denied", "write_only", "restricted"].contains(status.calendar) {
                            SSmallButton("Open Calendars settings") { Self.open("Privacy_Calendars") }
                        }
                        if ["denied", "write_only", "restricted"].contains(status.reminders) {
                            SSmallButton("Open Reminders settings") { Self.open("Privacy_Reminders") }
                        }
                        SSmallButton("Check again") { Task { await load() } }
                    }
                    .padding(.top, 2)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await load() }
        // Back from System Settings: read the grants again.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await load() }
        }
    }

    private func load() async {
        status = await store.botLocalDataStatus() ?? BotLocalDataStatus()
    }

    private func ask() {
        asking = true
        Task {
            status = await store.requestBotLocalDataAccess() ?? status
            asking = false
        }
    }

    static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
