import FondationKit
import SwiftUI
import UserNotifications

/// "Automations" section of the sidebar, above Bots (docs/automations/SPEC.md 8.1): one row per
/// automation (glyph, name, pink badge for items waiting for a review, green dot when on). The
/// header's "+" opens the template gallery. Shown as soon as the daemon serves `/api/automations`,
/// even empty, so the feature can be found. Polls the list every 30 s and posts a notification
/// when a night ends with something to review.
struct AutomationsSidebarSection: View {
    @Bindable var store: FondationStoreViewModel
    var automations: AutomationsStore = .shared
    let activeId: String?
    let onOpen: (AutomationSummary) -> Void
    /// False in the debug snapshot: keeps the sample store, never talks to the daemon.
    var live = true
    @State private var showGallery = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            // The Automations extension turned off in Settings > Extensions: no section (plan 3.6).
            if automations.available && MainPage.automation.isAvailable {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text("Automations").font(.system(size: 12, weight: .medium))
                        Spacer()
                        if automations.stopped {
                            Text("Stopped")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(FondationPalette.diffRed)
                                .help("Automations are stopped. Resume them from an automation's page.")
                        }
                        Button { showGallery = true } label: {
                            Image(systemName: "plus").font(.system(size: 11, weight: .medium))
                                .frame(width: 18, height: 18).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("New automation")
                        .accessibilityLabel("New automation")
                    }
                    .foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.leading, 18).padding(.trailing, 14)
                    .frame(height: 26)
                    ForEach(automations.automations) { a in
                        AutomationSidebarRow(automation: a, active: a.id == activeId) { onOpen(a) }
                    }
                }
                .padding(.bottom, 6)
            }
        }
        .sheet(isPresented: $showGallery) {
            AutomationTemplateGallery(automations: automations) { created in
                showGallery = false
                if let created { onOpen(created) }
            }
        }
        .task(id: store.baseURL) {
            guard live else { return }
            if automations.api !== store { automations.api = store }
            while !Task.isCancelled {
                await automations.load()
                AutomationDigestNotifier.post(automations.automations)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }
}

struct AutomationSidebarRow: View {
    let automation: AutomationSummary
    let active: Bool
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                AutomationGlyph(glyph: automation.glyph, tint: automation.tint, size: 18, dimmed: !automation.enabled)
                Text(automation.name)
                    .font(.system(size: 13.5, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? FStyle.fg(scheme) : automation.enabled ? FStyle.text(scheme) : FStyle.textMuted(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if automation.needsReview > 0 {
                    AutomationReviewBadge(automation.needsReview)
                } else if automation.running {
                    ProgressView().controlSize(.mini).help("A night is running")
                } else {
                    Circle()
                        .fill(automation.enabled ? AutomationColors.ok : FStyle.textDim(scheme))
                        .frame(width: 7, height: 7)
                        .help(automation.enabled ? "On" : "Off")
                }
            }
            .padding(.leading, 8).padding(.trailing, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(FStyle.fg(scheme).opacity(active ? (scheme == .dark ? 0.08 : 0.07) : hover ? 0.04 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, 10)
        .help(automation.nightPill())
        .accessibilityLabel("\(automation.name), \(automation.nightPill())\(automation.needsReview > 0 ? ", \(automation.needsReview) to review" : "")")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// One local notification per finished night with something to review (`unseen_digest`).
@MainActor
enum AutomationDigestNotifier {
    private static let key = "automations.notifiedRuns"

    static func post(_ list: [AutomationSummary]) {
        var done = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        for a in list {
            guard let d = a.unseenDigest, !done.contains(d.runId) else { continue }
            done.insert(d.runId)
            let content = UNMutableNotificationContent()
            content.title = d.title
            content.body = d.body
            content.userInfo = ["automationId": a.id]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "automation-\(d.runId)", content: content, trigger: nil))
        }
        UserDefaults.standard.set(Array(done.suffix(200)), forKey: key)
    }
}

/// "+" sheet: the templates. Only the nightly issue fixer can be created for now.
struct AutomationTemplateGallery: View {
    var automations: AutomationsStore
    let onDone: (AutomationSummary?) -> Void
    @State private var creating = false
    @State private var error: String?
    @Environment(\.colorScheme) private var scheme

    private var templates: [AutomationTemplateInfo] {
        automations.templates.isEmpty ? AutomationsSample.templates : automations.templates
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("New automation").font(.system(size: 17, weight: .semibold)).foregroundStyle(FStyle.fg(scheme))
                    Text("Pick a template. Trigger, steps and output are filled in; everything stays editable.")
                        .font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                }
                Spacer()
                Button { onDone(nil) } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).frame(width: 24, height: 24)
                }
                .buttonStyle(.plain).foregroundStyle(FStyle.textMuted(scheme))
                .keyboardShortcut(.cancelAction)
                .help("Close")
                .accessibilityLabel("Close")
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(templates) { t in
                    AutomationTemplateCard(template: t, busy: creating && t.available) { create(t) }
                }
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
            }
        }
        .padding(22)
        .frame(width: 660)
        .background(FondationPalette.contentBg(scheme))
        .task { await automations.loadTemplates() }
    }

    private func create(_ t: AutomationTemplateInfo) {
        guard t.available, !creating else { return }
        creating = true
        Task {
            let r = await automations.create(template: t.id)
            creating = false
            switch r {
            case .success(let a): onDone(a)
            case .failure(let e): error = e.message
            }
        }
    }
}

struct AutomationTemplateCard: View {
    let template: AutomationTemplateInfo
    var busy = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    AutomationGlyph(glyph: template.glyph, tint: template.tint, size: 30, dimmed: !template.available)
                    Spacer()
                    if !template.available {
                        Text("Coming soon")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(FStyle.textMuted(scheme))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Capsule().fill(FStyle.pill(scheme)))
                    } else if busy {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.bottom, 9)
                Text(template.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.fg(scheme))
                Text(template.summary)
                    .font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4).padding(.bottom, 9)
                Spacer(minLength: 0)
                Text(template.meta).font(.system(size: 10.5)).foregroundStyle(FStyle.textDim(scheme))
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(FStyle.cardBg(scheme)))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(template.available && hover ? AutomationColors.pink.opacity(0.6) : FStyle.hairline(scheme), lineWidth: 1)
            )
            .opacity(template.available ? 1 : 0.62)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!template.available)
        .onHover { hover = $0 }
        .help(template.available ? "Create “\(template.name)”" : "\(template.name) is coming soon")
    }
}
