import SwiftUI

// Opt-in screen and the Chats, Records and Accounts tabs of the Health page.

/// Health is off by default: this screen says what happens and lets the user pick what agents read.
struct HealthOptInView: View {
    let model: HealthModel
    let platform: HealthPlatform
    var still = false
    @State private var allowed: Set<HealthMetric> = Set(HealthMetric.allCases)
    @State private var working = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HealthScroll(still: still) {
            VStack(alignment: .leading, spacing: 20) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16).fill(HealthPalette.slot(8, scheme).opacity(scheme == .dark ? 0.22 : 0.12))
                    Image(systemName: "heart.text.square.fill").font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(HealthPalette.slot(8, scheme))
                }
                .frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Health").font(.system(size: 28, weight: .bold)).foregroundStyle(T3.textStrong(scheme))
                    Text("See your Apple Health trends in Fondation and ask your agents about them.")
                        .font(.system(size: 15)).foregroundStyle(T3.textMuted(scheme))
                }
                VStack(alignment: .leading, spacing: 14) {
                    bullet("iphone.and.arrow.forward", "Stays on your devices",
                           "Your iPhone computes daily totals and averages and sends them to your own Mac over Fondation Connect. Raw samples stay on the phone. Nothing goes to any cloud.")
                    bullet("lock.shield", "You choose what agents read",
                           "Agents only see the categories you allow below, through a read-only tool. Every read is listed in Accounts.")
                    bullet("trash", "Read only, delete anytime",
                           "Fondation never writes to Apple Health. Delete the synced data or turn Health off at any time.")
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Agents may read").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                        Spacer()
                        Button(allowed.count == HealthMetric.allCases.count ? "None" : "All") {
                            allowed = allowed.count == HealthMetric.allCases.count ? [] : Set(HealthMetric.allCases)
                        }
                        .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    ForEach(HealthSection.allCases) { s in
                        ForEach(s.metrics) { m in
                            Rectangle().fill(T3.divider(scheme)).frame(height: 0.5).padding(.leading, 14)
                            Toggle(isOn: Binding(get: { allowed.contains(m) }, set: { on in if on { allowed.insert(m) } else { allowed.remove(m) } })) {
                                HStack(spacing: 9) {
                                    Image(systemName: m.symbol).font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(HealthPalette.color(m, scheme)).frame(width: 18)
                                    Text(m.title).font(.system(size: 13.5)).foregroundStyle(T3.text(scheme))
                                }
                            }
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .padding(.horizontal, 14).padding(.vertical, 7)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 16).fill(T3.cardBg(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
                Text(platform == .phone
                     ? "Next, iOS asks which Apple Health types Fondation may read. You can change that later in Settings, Health, Data Access."
                     : "Then open Fondation on your iPhone, go to Health and connect Apple Health. The Mac has no Health data of its own.")
                    .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                Button {
                    working = true
                    Task { await model.turnOn(allowing: allowed); working = false }
                } label: {
                    HStack(spacing: 8) {
                        if working { ProgressView().controlSize(.small) }
                        Text("Turn on Health").font(.system(size: 15, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity).frame(height: 44)
                    .background(RoundedRectangle(cornerRadius: 12).fill(T3.textStrong(scheme)))
                    .foregroundStyle(T3.canvas(scheme))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(working)
                if let e = model.error {
                    Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                }
            }
            .padding(24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
    }

    private func bullet(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).foregroundStyle(T3.textStrong(scheme))
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                Text(text).font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct HealthCard<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme)) }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            content
        }
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
    }
}

struct HealthChatsTab: View {
    let chats: [HealthChatItem]
    let onOpen: (String) -> Void
    let onStart: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HealthCard(title: "Chats", subtitle: "Conversations started from Health") {
            if chats.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No health chats yet. Pick a suggestion on Home, or tap Ask about this on a metric.")
                        .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    Button("Go to Home", action: onStart).font(.system(size: 13, weight: .medium))
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            ForEach(chats) { c in
                Button { onOpen(c.id) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "bubble.left.fill").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                        Text(c.title.hasPrefix(healthChatTitlePrefix) ? String(c.title.dropFirst(healthChatTitlePrefix.count)) : c.title)
                            .font(.system(size: 13.5)).foregroundStyle(T3.text(scheme)).lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: Double(c.updatedAtMs) / 1000).formatted(.relative(presentation: .named)))
                            .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HealthRowStyle())
            }
        }
    }
}

/// What this Mac keeps: synced days per category, with coverage.
struct HealthRecordsTab: View {
    let model: HealthModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HealthCard(title: "Records", subtitle: "Daily summaries stored on your Mac (last 13 months at most)") {
            ForEach(HealthMetric.allCases) { m in
                let days = model.snapshot.days(m)
                HStack(spacing: 10) {
                    Image(systemName: m.symbol).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HealthPalette.color(m, scheme)).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(m.title).font(.system(size: 13.5)).foregroundStyle(T3.text(scheme))
                        Text(days.isEmpty ? "Nothing synced" : "\(days.first?.date ?? "") to \(days.last?.date ?? "")")
                            .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(T3.textMuted(scheme))
                    }
                    Spacer()
                    // Coverage of the last year, as a thin meter.
                    let cover = min(1, Double(days.count) / 365)
                    ZStack(alignment: .leading) {
                        Capsule().fill(T3.pill(scheme))
                        Capsule().fill(HealthPalette.color(m, scheme)).frame(width: 70 * cover)
                    }
                    .frame(width: 70, height: 5)
                    .accessibilityHidden(true)
                    Text("\(days.count) days").font(.system(size: 12).monospacedDigit()).foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 64, alignment: .trailing)
                }
                .padding(.horizontal, 16).padding(.vertical, 7)
            }
        }
    }
}

/// Sources, agent access per category, the read log, delete.
struct HealthAccountsTab: View {
    let model: HealthModel
    let platform: HealthPlatform
    let onDelete: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HealthCard(title: "Sources") {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8).fill(.white)
                        Image(systemName: "heart.fill").font(.system(size: 15)).foregroundStyle(T3.hex(0xFF2D55))
                    }
                    .frame(width: 32, height: 32)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Health\(model.snapshot.device.map { " on \($0)" } ?? "")").font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(T3.textStrong(scheme))
                        Text(model.snapshot.lastSyncMs > 0
                             ? "Last sync \(Date(timeIntervalSince1970: Double(model.snapshot.lastSyncMs) / 1000).formatted(.relative(presentation: .named)))"
                             : platform == .mac ? "Connect from Fondation on your iPhone" : "Not synced yet")
                            .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                    }
                    Spacer()
                    if model.phoneSync != nil {
                        Button(model.syncing ? "Syncing…" : "Sync now") { Task { await model.syncNow() } }
                            .font(.system(size: 12.5, weight: .medium))
                            .disabled(model.syncing)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 6)
            }
            HealthCard(title: "Agent access", subtitle: "What agents may read through the read-only fondation-health tool") {
                ForEach(HealthMetric.allCases) { m in
                    Toggle(isOn: Binding(get: { model.snapshot.allowed(m) }, set: { on in Task { await model.setAccess(m, on) } })) {
                        HStack(spacing: 9) {
                            Image(systemName: m.symbol).font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(HealthPalette.color(m, scheme)).frame(width: 18)
                            Text(m.title).font(.system(size: 13.5)).foregroundStyle(T3.text(scheme))
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .padding(.horizontal, 16).padding(.vertical, 5)
                }
            }
            HealthCard(title: "Agent reads", subtitle: "Every time an agent or a chat read your health data. Values are never logged.") {
                if model.snapshot.reads.isEmpty {
                    Text("No reads yet.").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        .padding(.horizontal, 16).padding(.bottom, 6)
                }
                ForEach(model.snapshot.reads.prefix(40)) { r in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: r.allowed ? "eye" : "eye.slash").font(.system(size: 12))
                            .foregroundStyle(T3.textMuted(scheme)).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(readTitle(r)).font(.system(size: 13)).foregroundStyle(T3.text(scheme))
                            Text(Date(timeIntervalSince1970: Double(r.atMs) / 1000).formatted(.dateTime.month(.abbreviated).day().hour().minute())
                                 + (r.allowed ? "" : " · refused"))
                                .font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16).padding(.vertical, 5)
                }
            }
            HealthCard(title: "Privacy") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Health data is kept in the Fondation data folder on this Mac, readable by your user only. It is never sent to Fondation's servers, never written to logs, and never used for anything but this page and the agents you allow.")
                        .font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button(role: .destructive, action: onDelete) { Label("Delete health data", systemImage: "trash") }
                            .font(.system(size: 13, weight: .medium))
                        Button { Task { await model.turnOff() } } label: { Label("Turn off Health", systemImage: "power") }
                            .font(.system(size: 13, weight: .medium))
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 6)
            }
        }
    }

    private func readTitle(_ r: HealthRead) -> String {
        let names = r.categories.compactMap { HealthMetric(rawValue: $0)?.title }
        let what = names.isEmpty ? "categories list" : names.joined(separator: ", ")
        let who = r.tool == "chat_context" ? "Chat context" : "Agent"
        let range = r.range.isEmpty ? "" : " (\(r.range))"
        return "\(who): \(what)\(range)"
    }
}
