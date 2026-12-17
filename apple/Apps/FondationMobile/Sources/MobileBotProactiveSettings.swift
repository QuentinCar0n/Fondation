import FondationKit
import SwiftUI

/// [bots] "Proactive" section of a bot's Settings on iPhone and iPad, same content as the Mac
/// (BotProactiveSettings.swift, SPEC 13.1). Each change goes to `PUT /api/bots/{id}/proactive` at
/// once, one after the other; the standing instructions on Save.
struct MobileBotProactiveSection: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var settings: BotProactiveSettings?
    @State private var failed = false
    @State private var instructions = ""
    @State private var saving: Task<Void, Never>?
    @State private var notices = MobileBotNotices.shared
    @Environment(\.mobileBotQuietFooters) private var quiet

    static let intervals: [(Int, String)] = [(15, "Every 15 min"), (30, "Every 30 min"), (60, "Every hour"),
                                             (120, "Every 2 hours"), (240, "Every 4 hours")]

    var body: some View {
        Group {
            if let settings {
                content(settings)
            } else {
                MSSection("Proactive") {
                    HStack(spacing: 10) {
                        if failed {
                            Text("Could not read the proactive settings").font(MSType.footnote).foregroundStyle(FondationPalette.diffRed)
                            Spacer()
                            MobileBotPillButton(title: "Try again") { Task { await load() } }
                        } else {
                            ProgressView().frame(maxWidth: .infinity)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .task(id: bot.id) { await load() }
    }

    @ViewBuilder
    private func content(_ s: BotProactiveSettings) -> some View {
        MSSection(quiet ? nil : "Proactive", footer: quiet ? nil : s.enabled
                  ? "\(bot.name) checks in on its own and writes only when something deserves you. Checks with nothing to say stay quiet."
                  : "Off: the bot only answers what it receives.") {
            MSSwitch(icon: quiet ? "clock.arrow.circlepath" : "sparkle", label: quiet ? "Check in on its own" : "Proactive", isOn: bind(\.enabled))
            if s.enabled {
                MSSeparator(icon: true)
                MSMenuRow(icon: "clock", label: "Check in",
                          options: Self.options(for: s.heartbeatMinutes).map { (String($0.0), $0.1, nil) },
                          selection: Binding(get: { String(s.heartbeatMinutes) }, set: { v in
                              var next = s
                              next.heartbeatMinutes = Int(v) ?? s.heartbeatMinutes
                              save(next)
                          }))
                MSSeparator(icon: true)
                MSSwitch(icon: "moon", label: "Quiet hours", subtitle: s.quietHours.enabled ? s.quietHours.label : nil,
                         isOn: bind(\.quietHours.enabled))
                if s.quietHours.enabled {
                    timeRow("From", \.quietHours.start)
                    timeRow("To", \.quietHours.end)
                }
                MSSeparator(icon: true)
                MSMenuRow(icon: "paperplane", label: "Writes to",
                          options: BotProactiveDelivery.allCases.map { ($0.rawValue, $0.label, nil) },
                          selection: Binding(get: { s.delivery.rawValue }, set: { v in
                              var next = s
                              next.delivery = BotProactiveDelivery(rawValue: v) ?? .app
                              save(next)
                          }))
            }
        }
        // Outside the switch: Mail & Calendar is also what lets the bot read them when asked (13.9).
        MSSection("Looks at", footer: quiet ? nil : "What the bot may read, and reviews at each check.") {
            ForEach(Array(BotProactiveSource.allCases.enumerated()), id: \.element) { i, src in
                MSSwitch(icon: src.symbol, label: src.label, subtitle: src.detail, isOn: sourceBinding(src), separated: i > 0)
                if src == .mailCalendar && s.sources.contains(.mailCalendar) {
                    MobileBotLocalDataAccess(store: store)
                }
            }
        }
        if s.enabled {
            MSSection("Standing instructions", footer: quiet ? nil : "Read at every check: what matters to you, what never to bother you with.") {
                VStack(alignment: .leading, spacing: 10) {
                    TextEditor(text: $instructions)
                        .font(.system(size: 15))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 96)
                        .padding(6)
                        .msInnerField()
                        .accessibilityLabel("Standing instructions")
                    HStack(spacing: 8) {
                        Text("\(instructions.count) / 4000").font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(instructions.count > 4000 ? FondationPalette.diffRed : T3M.muted)
                        Spacer()
                        if instructions != s.instructions {
                            MobileBotPillButton(title: "Revert") { instructions = s.instructions }
                        }
                        MobileBotPillButton(title: "Save", prominent: instructions != s.instructions,
                                            disabled: instructions == s.instructions || instructions.count > 4000) {
                            var next = s
                            next.instructions = instructions
                            save(next)
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
        }
        MSSection("Briefings") {
            MSSwitch(icon: "sun.horizon", label: "Morning briefing",
                     subtitle: s.briefings.morning.enabled ? "At \(s.briefings.morning.time)" : nil, isOn: bind(\.briefings.morning.enabled))
            if s.briefings.morning.enabled { timeRow("Time", \.briefings.morning.time) }
            MSSwitch(icon: "moon.stars", label: "Evening briefing",
                     subtitle: s.briefings.evening.enabled ? "At \(s.briefings.evening.time)" : nil, isOn: bind(\.briefings.evening.enabled),
                     separated: true)
            if s.briefings.evening.enabled { timeRow("Time", \.briefings.evening.time) }
        }
    }

    private func timeRow(_ label: String, _ kp: WritableKeyPath<BotProactiveSettings, String>) -> some View {
        HStack {
            Text(label).font(MSType.body).foregroundStyle(T3M.muted)
            Spacer()
            DatePicker(label, selection: dateBinding(kp), displayedComponents: .hourAndMinute)
                .labelsHidden()
                .tint(T3M.primary)
        }
        .padding(.leading, 56).padding(.trailing, 16).padding(.vertical, 6)
    }

    static func options(for current: Int) -> [(Int, String)] {
        intervals.contains { $0.0 == current } ? intervals : (intervals + [(current, "Every \(current) min")]).sorted { $0.0 < $1.0 }
    }

    // MARK: Bindings

    private func bind<V>(_ kp: WritableKeyPath<BotProactiveSettings, V>) -> Binding<V> {
        Binding(get: { settings![keyPath: kp] }, set: { v in
            guard var next = settings else { return }
            next[keyPath: kp] = v
            save(next)
        })
    }

    private func dateBinding(_ kp: WritableKeyPath<BotProactiveSettings, String>) -> Binding<Date> {
        Binding(get: {
            let p = (settings?[keyPath: kp] ?? "08:00").split(separator: ":").compactMap { Int($0) }
            return Calendar.current.date(bySettingHour: p.first ?? 8, minute: p.count > 1 ? p[1] : 0, second: 0, of: Date()) ?? Date()
        }, set: { d in
            guard var next = settings else { return }
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            next[keyPath: kp] = String(format: "%02d:%02d", c.hour ?? 8, c.minute ?? 0)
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

    private func save(_ next: BotProactiveSettings) {
        let previous = saving
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { settings = next }
        saving = Task {
            await previous?.value
            switch await store.saveBotProactiveSettings(bot.id, next) {
            case .success(let saved):
                if settings == next { settings = saved }
            case .failure(let e):
                notices.error("Could not save the proactive settings", e.message)
                await load()
            }
            await BotProactiveStore.shared.refresh(bot.id, store: store)
        }
    }
}

/// [bots] `USER.md` in the Memory part of the settings (SPEC 13.5): what the bot knows about the
/// user, saved over the version that was read.
struct MobileBotUserFileSection: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var text = ""
    @State private var saved: String?
    @State private var etag: String?
    @State private var failed = false
    @State private var conflict = false
    @State private var notices = MobileBotNotices.shared
    @Environment(\.mobileBotQuietFooters) private var quiet

    var body: some View {
        MSSection("About you", footer: quiet ? nil : "USER.md: preferences, people, habits. Read at every turn. Accepted suggestions from Today go to MEMORY.md.") {
            VStack(alignment: .leading, spacing: 10) {
                if failed {
                    HStack(spacing: 8) {
                        Text("Could not read USER.md").font(MSType.footnote).foregroundStyle(FondationPalette.diffRed)
                        Spacer()
                        MobileBotPillButton(title: "Try again") { Task { await load() } }
                    }
                } else if saved == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    if conflict {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(FondationPalette.amber)
                            Text("USER.md changed meanwhile").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                            Spacer()
                            MobileBotPillButton(title: "Reload") { Task { await load() } }
                            MobileBotPillButton(title: "Overwrite", prominent: true) { save(overwrite: true) }
                        }
                    }
                    TextEditor(text: $text)
                        .font(.system(size: 13, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 140)
                        .padding(6)
                        .msInnerField()
                        .accessibilityLabel("USER.md")
                    HStack(spacing: 8) {
                        Text("\(text.utf8.count.formatted()) bytes").font(.system(size: 12).monospacedDigit()).foregroundStyle(T3M.muted)
                        Spacer()
                        MobileBotPillButton(title: "Save", prominent: text != saved && !conflict,
                                            disabled: text == saved || conflict) { save(overwrite: false) }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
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
                notices.success("USER.md saved")
            case .conflict:
                conflict = true
            case .failed(let msg):
                notices.error("Could not save USER.md", msg)
            }
        }
    }
}

/// Under "Mail & Calendar": what the Mac's helper may read. The grants live on the Mac: Allow
/// shows the Calendars and Reminders prompts there; refusals are changed in its System Settings.
struct MobileBotLocalDataAccess: View {
    @Bindable var store: FondationStoreViewModel
    @State private var status: BotLocalDataStatus?
    @State private var asking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let status {
                ForEach(status.lines, id: \.label) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: line.ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(line.ok ? BotProactiveStyle.green : BotProactiveStyle.amber)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(line.label).font(MSType.footnoteMedium).foregroundStyle(T3M.fg)
                            Text(line.detail).font(MSType.footnote).foregroundStyle(T3M.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                if status.canAsk && status.helper == "ok" {
                    MobileBotPillButton(title: asking ? "Asking on the Mac…" : "Allow on the Mac", prominent: true, disabled: asking) {
                        asking = true
                        Task {
                            self.status = await store.requestBotLocalDataAccess() ?? status
                            asking = false
                        }
                    }
                    Text("The Mac shows the prompts: answer them there.").font(MSType.caption).foregroundStyle(T3M.muted)
                } else if status.needsSystemSettings {
                    Text("Change it in the Mac's System Settings › Privacy & Security.").font(MSType.caption).foregroundStyle(T3M.muted)
                }
            } else {
                ProgressView().tint(T3M.muted)
            }
        }
        .padding(.leading, 47.5).padding(.trailing, 16).padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { status = await store.botLocalDataStatus() ?? BotLocalDataStatus() }
    }
}
