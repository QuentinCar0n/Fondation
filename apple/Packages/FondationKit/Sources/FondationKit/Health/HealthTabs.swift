import SwiftUI

// The Chats, Records and Accounts tabs of the Health page (the opt-in screen is in HealthSetup.swift).

struct HealthCard<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                if let subtitle { Text(subtitle).font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme)) }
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
        HealthCard(title: "Chats", subtitle: "Conversations started from Health") {
            if chats.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("No health chats yet. Pick a suggestion on Home.")
                        .font(.system(size: 15)).foregroundStyle(T3.textMuted(scheme))
                    Button("Go to Home", action: onStart)
                        .healthGlassButton()
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            ForEach(chats) { c in
                Button { onOpen(c.id) } label: {
                    HStack(spacing: 10) {
                        Text(c.title.hasPrefix(healthChatTitlePrefix) ? String(c.title.dropFirst(healthChatTitlePrefix.count)) : c.title)
                            .font(.system(size: 15)).foregroundStyle(T3.text(scheme)).lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: Double(c.updatedAtMs) / 1000).formatted(.relative(presentation: .named)))
                            .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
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
        HealthCard(title: "Records", subtitle: "Daily summaries stored on your Mac (last 13 months at most)") {
            ForEach(HealthMetric.allCases) { m in
                let days = model.snapshot.days(m)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.title).font(.system(size: 15)).foregroundStyle(T3.text(scheme))
                        Text(days.isEmpty ? "Nothing synced" : "\(days.first?.date ?? "") to \(days.last?.date ?? "")")
                            .font(.system(size: 13).monospacedDigit()).foregroundStyle(T3.textMuted(scheme))
                    }
                    Spacer()
                    Text("\(days.count) days").font(.system(size: 13).monospacedDigit()).foregroundStyle(T3.textMuted(scheme))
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
            HealthCard(title: "Sources") {
                HStack(spacing: 12) {
                    Image(systemName: "heart.fill").font(.system(size: 17)).foregroundStyle(T3.hex(0xFF2D55))
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Health\(model.snapshot.device.map { " on \($0)" } ?? "")").font(.system(size: 15, weight: .medium))
                            .foregroundStyle(T3.textStrong(scheme))
                        Text(model.snapshot.lastSyncMs > 0
                             ? "Last sync \(Date(timeIntervalSince1970: Double(model.snapshot.lastSyncMs) / 1000).formatted(.relative(presentation: .named)))"
                             : platform == .mac ? "Connect from Fondation on your iPhone" : "Not synced yet")
                            .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    }
                    Spacer()
                    if model.phoneSync != nil {
                        Button(model.syncing ? "Syncing…" : "Sync now") { Task { await model.syncNow() } }
                            .healthGlassButton()
                            .disabled(model.syncing)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            HealthCard(title: "Agent access", subtitle: "What agents may read through the read-only fondation-health tool") {
                ForEach(HealthMetric.allCases) { m in
                    Toggle(isOn: Binding(get: { model.snapshot.allowed(m) }, set: { on in Task { await model.setAccess(m, on) } })) {
                        Text(m.title).font(.system(size: 15)).foregroundStyle(T3.text(scheme))
                    }
                    .toggleStyle(.switch)
                    .controlSize(platformControlSize)
                    .padding(.horizontal, 16).padding(.vertical, 4)
                }
            }
            HealthCard(title: "Agent reads", subtitle: "Every time an agent or a chat read your health data. Values are never logged.") {
                if model.snapshot.reads.isEmpty {
                    Text("No reads yet.").font(.system(size: 15)).foregroundStyle(T3.textMuted(scheme))
                        .padding(.horizontal, 16).padding(.bottom, 8)
                }
                ForEach(model.snapshot.reads.prefix(40)) { r in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(readTitle(r)).font(.system(size: 15)).foregroundStyle(T3.text(scheme))
                            Text(Date(timeIntervalSince1970: Double(r.atMs) / 1000).formatted(.dateTime.month(.abbreviated).day().hour().minute())
                                 + (r.allowed ? "" : " · refused"))
                                .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
            }
            HealthCard(title: "Privacy") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Health data is kept in the Fondation data folder on this Mac, readable by your user only. It is never sent to Fondation's servers, never written to logs, and never used for anything but this page and the agents you allow.")
                        .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(role: .destructive, action: onDelete) { Text("Delete data") }
                            .healthGlassButton()
                        Button { Task { await model.turnOff() } } label: { Text("Turn off Health") }
                            .healthGlassButton()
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
