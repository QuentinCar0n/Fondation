import SwiftUI

// The Chats, Records and Accounts tabs of the Health page (the opt-in screen is in HealthSetup.swift).

struct HealthCard<Content: View>: View {
    let title: String
    var subtitle: String?
    var symbol: String?
    var hue: DataHue = .graphite
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                DataCardHeader(title: title, symbol: symbol, hue: hue)
                if let subtitle { Text(subtitle).textFont(.style(.footnote)).foregroundStyle(DataSurface.secondary(scheme)) }
            }
            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 8)
            content
        }
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .healthSurface(scheme)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct HealthChatsTab: View {
    let chats: [HealthChatItem]
    let onOpen: (String) -> Void
    let onStart: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HealthCard(title: "Chats", subtitle: "Conversations started from Health", symbol: "bubble.left.and.text.bubble.right.fill", hue: .accent) {
            if chats.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("No health chats yet. Pick a suggestion on Home.")
                        .textFont(.style(.subheadline)).foregroundStyle(DataSurface.secondary(scheme))
                    Button("Go to Home", action: onStart)
                        .healthButton()
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            ForEach(chats) { c in
                Button { onOpen(c.id) } label: {
                    HStack(spacing: 10) {
                        Text(c.title.hasPrefix(healthChatTitlePrefix) ? String(c.title.dropFirst(healthChatTitlePrefix.count)) : c.title)
                            .textFont(.style(.subheadline)).foregroundStyle(DataSurface.primary(scheme)).lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: Double(c.updatedAtMs) / 1000).formatted(.relative(presentation: .named)))
                            .textFont(.style(.footnote)).foregroundStyle(DataSurface.secondary(scheme))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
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
        HealthCard(title: "Records", subtitle: "Daily summaries stored on your Mac (last 13 months at most)", symbol: "tray.full.fill", hue: .blue) {
            ForEach(HealthMetric.allCases) { m in
                let days = model.snapshot.days(m)
                HStack(spacing: 12) {
                    Image(systemName: m.symbol)
                        .textFont(.style(.footnote, weight: .semibold))
                        .foregroundStyle(m.hue.ink(scheme))
                        .frame(width: 30, height: 30)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(m.hue.wash(scheme)))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.title).textFont(.style(.subheadline)).foregroundStyle(DataSurface.primary(scheme))
                        Text(days.isEmpty ? "Nothing synced" : "\(days.first?.date ?? "") to \(days.last?.date ?? "")")
                            .textFont(.style(.footnote).monospacedDigit()).foregroundStyle(DataSurface.secondary(scheme))
                    }
                    Spacer()
                    Text("\(days.count) days").textFont(.style(.footnote).monospacedDigit()).foregroundStyle(DataSurface.secondary(scheme))
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .accessibilityElement(children: .combine)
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
            HealthCard(title: "Sources", symbol: "antenna.radiowaves.left.and.right", hue: .teal) {
                HStack(spacing: 12) {
                    Image(systemName: "heart.fill").textFont(.style(.body, weight: .semibold)).foregroundStyle(DataHue.red.ink(scheme))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Health\(model.snapshot.device.map { " on \($0)" } ?? "")").textFont(.style(.subheadline, weight: .medium))
                            .foregroundStyle(DataSurface.primary(scheme))
                        Text(model.snapshot.lastSyncMs > 0
                             ? "Last sync \(Date(timeIntervalSince1970: Double(model.snapshot.lastSyncMs) / 1000).formatted(.relative(presentation: .named)))"
                             : platform == .mac ? "Connect from Fondation on your iPhone" : "Not synced yet")
                            .textFont(.style(.footnote)).foregroundStyle(DataSurface.secondary(scheme))
                    }
                    Spacer()
                    if model.phoneSync != nil {
                        Button(model.syncing ? "Syncing…" : "Sync now") { Task { await model.syncNow() } }
                            .healthButton()
                            .disabled(model.syncing)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            HealthCard(title: "Agent access", subtitle: "What agents may read through the read-only fondation-health tool", symbol: "lock.shield.fill", hue: .accent) {
                ForEach(HealthMetric.allCases) { m in
                    Toggle(isOn: Binding(get: { model.snapshot.allowed(m) }, set: { on in Task { await model.setAccess(m, on) } })) {
                        HealthMetricLabel(metric: m)
                    }
                    .tint(DataHue.accent.mark(scheme))
                    .toggleStyle(.switch)
                    .controlSize(platformControlSize)
                    .padding(.horizontal, 16).padding(.vertical, 4)
                }
            }
            HealthCard(title: "Agent reads", subtitle: "Every time an agent or a chat read your health data. Values are never logged.", symbol: "list.bullet.clipboard.fill", hue: .graphite) {
                if model.snapshot.reads.isEmpty {
                    Text("No reads yet.").textFont(.style(.subheadline)).foregroundStyle(DataSurface.secondary(scheme))
                        .padding(.horizontal, 16).padding(.bottom, 8)
                }
                let reads = Array(model.snapshot.reads.prefix(40))
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(reads.enumerated()), id: \.element.id) { i, r in
                        let at = Date(timeIntervalSince1970: Double(r.atMs) / 1000)
                        TimelineRow(time: at.formatted(.dateTime.hour().minute()), title: readTitle(r),
                                    detail: at.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) + (r.allowed ? "" : ", refused"),
                                    hue: r.allowed ? .accent : .red, symbol: r.allowed ? "checkmark" : "xmark",
                                    isFirst: i == 0, isLast: i == reads.count - 1)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            HealthCard(title: "Privacy", symbol: "hand.raised.fill", hue: .mint) {
                VStack(alignment: .leading, spacing: 12) {
                    PageNote("Privacy", "Health data stays on \(platform == .mac ? "this Mac" : "your Mac"). It is kept in the Fondation data folder, readable by your user only. It is never sent to Fondation's servers, never written to logs, and never used for anything but this page and the agents you allow.")
                        .textFont(.style(.footnote)).foregroundStyle(DataSurface.secondary(scheme))
                    HStack(spacing: 8) {
                        Button(role: .destructive, action: onDelete) { Text("Delete data") }
                            .healthButton()
                        Button { Task { await model.turnOff() } } label: { Text("Turn off Health") }
                            .healthButton()
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
    }

    private var platformControlSize: ControlSize { platform == .mac ? .small : .regular }

    private func readTitle(_ r: HealthRead) -> String {
        let names = r.categories.compactMap { HealthMetric(rawValue: $0)?.title }
        let what = names.isEmpty ? "categories list" : names.joined(separator: ", ")
        let who = r.tool == "chat_context" ? "Chat context" : "Agent"
        let range = r.range.isEmpty ? "" : " (\(r.range))"
        return "\(who): \(what)\(range)"
    }
}

/// The symbol and the name of a metric, as a switch of "Agent access" shows them.
struct HealthMetricLabel: View {
    let metric: HealthMetric
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: metric.symbol).textFont(.style(.footnote, weight: .semibold)).foregroundStyle(metric.hue.ink(scheme))
                .glyphColumn(22).accessibilityHidden(true)
            Text(metric.title).textFont(.style(.subheadline)).foregroundStyle(DataSurface.primary(scheme))
            Spacer(minLength: 8)
        }
    }
}
