import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Guest links on the owner's side, shared by the Mac and iOS thread views (T3
// `GuestShareControls.tsx` / iOS `ThreadGuestShareBar.tsx`): the header status with "Stop sharing",
// and the guest's waiting messages, each sent to the agent or dismissed by the owner.

/// T3 `guestMessageStyle`: the guest's colour (fuchsia).
public enum GuestStyle {
    public static func tint(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.91, green: 0.47, blue: 0.98) : Color(red: 0.75, green: 0.15, blue: 0.83)
    }
}

/// "{guestName} is a guest" with "Stop sharing" (confirmed). Hidden without a link.
public struct GuestShareBanner: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var monitor: GuestShareMonitor
    let store: FondationStoreViewModel
    @State private var confirm = false
    @State private var stopping = false

    public init(monitor: GuestShareMonitor, store: FondationStoreViewModel) {
        self.monitor = monitor
        self.store = store
    }

    public var body: some View {
        if let share = monitor.share {
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                HStack(spacing: 8) {
                    Image(systemName: "person.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(GuestStyle.tint(scheme))
                        .accessibilityHidden(true)
                    Text(share.statusLabel(now: ctx.date))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(T3.fg(scheme))
                        .lineLimit(1)
                    if !share.expired(now: ctx.date) {
                        Text(share.timeLeft(now: ctx.date))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(T3.fgMuted(scheme))
                    }
                    Button { confirm = true } label: {
                        Text("Stop sharing")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(T3.fgMuted(scheme))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(stopping)
                    .accessibilityIdentifier("guest-stop-sharing")
                }
                .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 4)
                .fondationGlass(Capsule(), fallback: T3.cardBg(scheme), border: T3.border(scheme))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("guest-share-banner")
            }
            .confirmationDialog("Stop sharing?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Stop sharing", role: .destructive) {
                    stopping = true
                    Task { await monitor.stop(store); stopping = false }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The guest loses access and the link stops working.")
            }
        }
    }
}

/// The guest's messages waiting at the end of the timeline, each with Dismiss and Send.
public struct GuestPendingMessagesView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var monitor: GuestShareMonitor
    let store: FondationStoreViewModel

    public init(monitor: GuestShareMonitor, store: FondationStoreViewModel) {
        self.monitor = monitor
        self.store = store
    }

    public var body: some View {
        if let share = monitor.share, !share.pending.isEmpty {
            let name = share.guestName ?? "Guest"
            let count = share.pending.count
            VStack(alignment: .trailing, spacing: 14) {
                ForEach(share.pending) { m in
                    card(m, name: name)
                }
                if let e = monitor.error {
                    Text(e).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(count == 1 ? "1 guest message waiting" : "\(count) guest messages waiting")
            .accessibilityIdentifier("guest-pending-messages")
        }
    }

    private func card(_ m: GuestShareMessage, name: String) -> some View {
        let busy = monitor.busy.contains(m.id)
        return VStack(alignment: .trailing, spacing: 6) {
            Text(name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(GuestStyle.tint(scheme))
                .accessibilityLabel("\(name) (guest)")
            VStack(alignment: .leading, spacing: 8) {
                if !m.attachments.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(m.attachments, id: \.hashBlake3) { a in
                            Label(a.filename, systemImage: a.mime.hasPrefix("image/") ? "photo" : "doc")
                                .font(.system(size: 11))
                                .lineLimit(1)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(T3.pill(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
                if !m.text.isEmpty {
                    Text(m.text)
                        .font(.system(size: 13))
                        .foregroundStyle(T3.text(scheme))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(GuestStyle.tint(scheme).opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(GuestStyle.tint(scheme).opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .frame(maxWidth: 520, alignment: .trailing)
            HStack(spacing: 6) {
                Button { Task { await monitor.resolve(store, m, send: false) } } label: {
                    Text("Dismiss").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fgMuted(scheme))
                        .padding(.horizontal, 10).padding(.vertical, 4).contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss message from \(name)")
                .accessibilityIdentifier("guest-dismiss-\(m.id)")
                Button { Task { await monitor.resolve(store, m, send: true) } } label: {
                    Text("Send").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3.sendGlyph(scheme))
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(T3.sendFill(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Send message from \(name)")
                .accessibilityIdentifier("guest-send-\(m.id)")
            }
            .disabled(busy)
            .opacity(busy ? 0.5 : 1)
        }
    }
}

/// Mac "Share with guest" dialog body (T3 `GuestShareDialog`): make the link, then copy it.
public struct GuestShareCreateView: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let threadId: String
    let onClose: () -> Void
    @State private var active: GuestShareState?
    @State private var creating = false
    @State private var url: String?
    @State private var failed: String?
    @State private var copied = false

    public init(store: FondationStoreViewModel, threadId: String, onClose: @escaping () -> Void) {
        self.store = store
        self.threadId = threadId
        self.onClose = onClose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share with guest").font(T3.heading(15))
                .foregroundStyle(T3.textStrong(scheme))
            Text("The guest sees the thread as you do, including command output and the agent's reasoning. Each message they send waits for you.")
                .font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            if let url {
                HStack(spacing: 8) {
                    Text(url)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(T3.composerBg(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(T3.border(scheme)))
                        .accessibilityLabel("Guest link")
                        .accessibilityIdentifier("guest-link")
                    Button { copy(url) } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                Text("Send it to one person. It works once and expires in 24 hours.")
                    .font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
            } else {
                Text(active != nil ? "A new link ends the current one." : "The link works once and expires in 24 hours.")
                    .font(.system(size: 13)).foregroundStyle(T3.fg(scheme))
            }
            if let failed {
                Text(failed).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if url != nil {
                    Button("Done", action: onClose).keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", action: onClose).disabled(creating)
                    Button(creating ? "Creating..." : "Create link") { Task { await create() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(creating)
                        .accessibilityIdentifier("guest-create-link")
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .task { active = try? await store.guestShare(threadId: threadId) }
    }

    private func create() async {
        creating = true
        failed = nil
        defer { creating = false }
        do {
            let c = try await store.createGuestShare(threadId: threadId)
            url = c.url
            active = c.share
        } catch {
            failed = (error as? GuestShareError)?.message ?? "Could not create a guest link."
        }
    }

    private func copy(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }
}
