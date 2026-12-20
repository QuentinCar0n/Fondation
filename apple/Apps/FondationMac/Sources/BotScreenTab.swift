import AppKit
import FondationKit
import SwiftUI

/// Screen tab of a bot: its latest capture, refreshed by long-poll (`botScreen(since:waitMs:)`),
/// with a freshness chip, the target of the card waiting for an answer ringed, who drives the
/// screen now (under the capture), and "Take control" (pauses the bot) or "Resume".
struct BotScreenTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Environment(\.colorScheme) private var scheme
    @State private var image: NSImage?
    @State private var etag: String?
    @State private var updatedAt: Date?
    @State private var busy = false
    @State private var actionError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            capture
            HStack(alignment: .center, spacing: 10) {
                holderLabel
                Spacer(minLength: 12)
                controlButton
            }
            if let actionError {
                Text(actionError).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: bot.id) { await poll() }
    }

    // MARK: Screen holder

    /// Who drives the screen, under the capture. One bot at a time (daemon screen lease).
    private var holderLabel: some View {
        let holder = store.botScreenHolder
        let name = holder.flatMap { h in store.bots.first(where: { $0.id == h })?.name }
        let waits = holder != nil && holder != bot.id
        return HStack(spacing: 7) {
            Image(systemName: "display").font(.system(size: 12))
                .foregroundStyle(waits ? FondationPalette.amber : FStyle.textMuted(scheme))
            Text(BotScreenHolderText.line(botName: bot.name, botId: bot.id, holderId: holder, holderName: name))
                .font(.system(size: 12.5, weight: holder == nil ? .regular : .medium))
                .foregroundStyle(holder == nil ? FStyle.textMuted(scheme) : FStyle.fg(scheme))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .help(waits ? String("This bot waits for the screen before it acts on it.") : String(""))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var controlButton: some View {
        switch bot.status {
        case .paused:
            Button { run { await store.resumeBot(bot.id) } } label: { Label("Resume", systemImage: "play.fill") }
                .fAccentProminentButton(glass: false)
                .disabled(busy || store.botsStopped)
        case .idle, .working, .waitingApproval:
            Button { run { await store.pauseBot(bot.id) } } label: { Label("Take control", systemImage: "hand.raised") }
                .buttonStyle(.bordered)
                .disabled(busy)
                .help("Pause the bot so you can use the Mac. It stays paused until you resume it.")
        case .blocked:
            Button { run { await store.resumeBot(bot.id) } } label: { Label("Try again", systemImage: "arrow.clockwise") }
                .fAccentProminentButton(glass: false)
                .disabled(busy || store.botsStopped)
                .help("Once the permission is granted in System Settings, let the bot work again")
        default:
            EmptyView()
        }
    }

    /// "Live" (green dot) under 5 s, "12 s ago" after, "Paused" while the bot is paused.
    private func freshnessChip(_ at: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let f = BotScreenFreshness.of(capturedAt: at, paused: bot.status == .paused, now: ctx.date)
            HStack(spacing: 5) {
                if f == .live { Circle().fill(Color.green).frame(width: 6, height: 6) }
                Text(f.label).font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(f == .live ? Color.primary : Color.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(.regularMaterial, in: Capsule())
            .padding(8)
            .help("Captured \(at.formatted(date: .omitted, time: .standard))")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(f.label), captured \(at.formatted(date: .omitted, time: .standard))")
        }
    }

    // MARK: Capture

    @ViewBuilder
    private var capture: some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .overlay {
                    if let target = cardTarget {
                        GeometryReader { geo in
                            let r = previewRingRect(target: target, in: geo.size)
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(FondationPalette.amber, lineWidth: 2.5)
                                .frame(width: max(r.width, 8), height: max(r.height, 8))
                                .position(x: r.midX, y: r.midY)
                        }
                        .accessibilityLabel("Target of the action waiting for your OK")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(FStyle.border(scheme), lineWidth: 1))
                .overlay(alignment: .topLeading) { if let updatedAt { freshnessChip(updatedAt) } }
                .frame(maxWidth: .infinity, alignment: .top)
                .accessibilityLabel("Latest screenshot taken by \(bot.name)")
        } else {
            VStack(spacing: 8) {
                Image(systemName: "rectangle.dashed").font(.system(size: 28, weight: .light)).foregroundStyle(FStyle.textDim(scheme))
                Text("No screenshot yet").font(.system(size: 14, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                Text("When \(bot.name) looks at the screen, its latest capture shows here and updates as it works.")
                    .font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity, minHeight: 260)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FStyle.fg(scheme).opacity(0.03)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(FStyle.border(scheme), style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
        }
    }

    /// Target (`preview_target`) of the bot's card waiting in its home thread, shown on the live
    /// capture. Only while the bot waits for that answer: an old card's target would be stale.
    private var cardTarget: [Double]? {
        guard bot.status == .waitingApproval,
              let page = store.currentPage, page.thread.id == bot.homeThreadId else { return nil }
        return page.items.last { $0.kind.previewPath != nil && $0.kind.decision == nil && $0.kind.previewTarget != nil }?
            .kind.previewTarget
    }

    /// Long-poll: the daemon holds each request up to 1.5 s until the capture changes.
    private func poll() async {
        image = nil
        etag = nil
        updatedAt = nil
        while !Task.isCancelled {
            let started = Date()
            var fresh = false
            if let (data, tag) = await store.botScreen(bot.id, since: etag, waitMs: 1500) {
                if let img = NSImage(data: data) {
                    image = img
                    updatedAt = Date()
                }
                // A reply without a tag keeps the last one: asking with no tag would return the
                // same capture at once, again and again.
                fresh = !tag.isEmpty && tag != etag
                if !tag.isEmpty { etag = tag }
            }
            // Any reply that came back at once: a new capture waits 0.5 s (at most two frames a
            // second), anything else (an error, the daemon away, no tag) 2 s. Never a busy loop.
            if !Task.isCancelled, Date().timeIntervalSince(started) < 0.5 {
                try? await Task.sleep(for: .seconds(fresh ? 0.5 : 2))
            }
        }
    }

    private func run(_ action: @escaping () async -> String?) {
        busy = true
        Task {
            actionError = await action()
            busy = false
        }
    }
}
