import FondationKit
import SwiftUI
import UIKit

/// [bots] Screen tab of a bot: its latest capture of the Mac, refreshed by long-poll
/// (`botScreen(since:waitMs:)`, not a video stream), the target of the card waiting for an answer
/// ringed, who drives the screen now, and "Take control" (pauses the bot) or "Resume".
struct MobileBotScreenTab: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var image: UIImage?
    @State private var etag: String?
    @State private var updatedAt: Date?
    @State private var busy = false
    @State private var notices = MobileBotNotices.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 10) {
                    MobileBotHolderLine(store: store, holder: store.botScreenHolder, forBotId: bot.id)
                    Spacer(minLength: 8)
                    controlButton
                }
                capture
                if let updatedAt {
                    Text("Captured \(updatedAt.formatted(date: .omitted, time: .standard))")
                        .font(.system(size: 12)).foregroundStyle(T3M.muted)
                }
            }
            .padding(16)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        // The poll stops in the background (read-aloud or picture in picture keep the app alive)
        // and starts again in the foreground. `.background` only: Split View keeps the feed.
        .task(id: "\(bot.id)|\(scenePhase == .background)") {
            guard scenePhase != .background else { return }
            await poll()
        }
        // A new bot clears the last capture; coming back to the foreground keeps it.
        .onChange(of: bot.id) {
            image = nil
            etag = nil
            updatedAt = nil
        }
    }

    @ViewBuilder
    private var controlButton: some View {
        switch bot.status {
        case .paused:
            MobileBotPillButton(title: "Resume", icon: "play.fill", prominent: true, disabled: busy || store.botsStopped) {
                act("Could not resume the bot") { await store.resumeBot(bot.id) }
            }
        case .idle, .working, .waitingApproval:
            MobileBotPillButton(title: "Take control", icon: "hand.raised.fill", disabled: busy) {
                act("Could not pause the bot") { await store.pauseBot(bot.id) }
            }
            .accessibilityHint("Pauses the bot so you can use the Mac. It stays paused until you resume it.")
        case .blocked:
            MobileBotPillButton(title: "Try again", icon: "arrow.clockwise", prominent: true, disabled: busy || store.botsStopped) {
                act("Could not start the bot again") { await store.resumeBot(bot.id) }
            }
            .accessibilityHint("Once the permission is granted on the Mac, lets the bot work again")
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var capture: some View {
        if let image {
            Image(uiImage: image)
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
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(T3M.border, lineWidth: 1))
                .accessibilityLabel("Latest screenshot taken by \(bot.name)\(cardTarget != nil ? ", target ringed" : "")")
        } else {
            VStack(spacing: 8) {
                Image(systemName: "rectangle.dashed").font(.system(size: 30, weight: .light)).foregroundStyle(T3M.tertiary)
                    .accessibilityHidden(true)
                Text("No screenshot yet").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                Text("When \(bot.name) looks at the screen, its latest capture shows here and updates as it works.")
                    .font(.system(size: 14)).foregroundStyle(T3M.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            .frame(maxWidth: .infinity, minHeight: 240)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3M.fg.opacity(0.03)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(T3M.border, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
        }
    }

    /// Target (`preview_target`) of the bot's card waiting in its home thread, drawn on the live
    /// capture. Only while the bot waits for that answer: an old card's target would be stale.
    private var cardTarget: [Double]? {
        guard bot.status == .waitingApproval,
              let page = store.currentPage, page.thread.id == bot.homeThreadId else { return nil }
        return page.items.last { $0.kind.previewPath != nil && $0.kind.decision == nil && $0.kind.previewTarget != nil }?
            .kind.previewTarget
    }

    /// Long-poll: the daemon holds each request up to 1.5 s until the capture changes.
    private func poll() async {
        while !Task.isCancelled {
            let started = Date()
            var fresh = false
            if let (data, tag) = await store.botScreen(bot.id, since: etag, waitMs: 1500) {
                // Decoded off the main thread: drawing a lazy UIImage would decode it there.
                if let img = await UIImage(data: data)?.byPreparingForDisplay() {
                    image = img
                    updatedAt = Date()
                }
                // A reply without a tag keeps the last one: asking with no tag would return the
                // same capture at once, again and again.
                fresh = !tag.isEmpty && tag != etag
                if !tag.isEmpty { etag = tag }
            }
            // A reply that came back at once: a new capture waits 0.5 s (at most two frames a
            // second), anything else (an error, the daemon away, no tag) 2 s. Never a busy loop.
            if !Task.isCancelled, Date().timeIntervalSince(started) < 0.5 {
                try? await Task.sleep(for: .seconds(fresh ? 0.5 : 2))
            }
        }
    }

    private func act(_ failure: String, _ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { notices.error(failure, msg) }
            busy = false
        }
    }
}
