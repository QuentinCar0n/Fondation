import FondationKit
import SwiftUI
import UIKit

// [menus] Design review NAV-6: the thread's "…" menu on iPhone. Top: a row of three actions
// (Rename, Pin, Share), Model and Permissions. Middle: Files, Terminal, Git (MobileEmbeddedChrome).
// Bottom: Copy Link, Archive, Delete. Every entry calls a path that already exists: the store's
// thread update, archive and delete calls, the guest share sheet, the composer's model sheet and
// permission mode.

/// Rename and delete dialogs of the menu, shared between the menu and its host.
@MainActor @Observable
final class MobileThreadMenuModel {
    static let shared = MobileThreadMenuModel()
    var renaming: ThreadSummary?
    var renameText = ""
    var deleting: ThreadSummary?
    private init() {}
}

/// Top of the menu: the action row, Model and Permissions.
struct MobileThreadMenuTop: View {
    var store: FondationStoreViewModel
    let threadId: String
    /// Short name of the model the next message uses ("Opus 5.5").
    let modelName: String
    let onModel: () -> Void
    @Binding var permission: String

    private var thread: ThreadSummary? { store.selectedThread?.id == threadId ? store.selectedThread : nil }

    var body: some View {
        if let t = thread {
            ControlGroup {
                Button {
                    MobileThreadMenuModel.shared.renameText = t.title
                    MobileThreadMenuModel.shared.renaming = t
                } label: { Label("Rename", systemImage: "pencil") }
                if !MainChatCenter.shared.owns(t) { // #28: always first, once
                    Button {
                        Task { await store.updateThread(threadId: t.id, pinned: t.pinned != true) }
                    } label: { Label(t.pinned == true ? "Unpin" : "Pin", systemImage: t.pinned == true ? "pin.slash" : "pin") }
                }
                Button { MobileScreens.push(.guestShare(threadId: t.id)) } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
            .controlGroupStyle(.compactMenu)
        }
        Button(action: onModel) {
            Label("Model…", systemImage: "cpu")
            if !modelName.isEmpty { Text(modelName) }
        }
        Picker(selection: $permission) {
            ForEach(Self.modes, id: \.raw) { m in
                Label(m.title, systemImage: m.symbol).tag(m.raw)
            }
        } label: {
            Label("Permissions", systemImage: "checkmark.shield")
            Text(Self.modes.first { $0.raw == permission }?.title ?? "Auto")
        }
        .pickerStyle(.menu)
        // #12: the per-chat coordinator switch (off by default).
        if let t = thread, CoordinatorMode.canSwitch(t) {
            let state = store.coordinatorSwitch(t)
            Toggle(isOn: Binding(get: { t.isCoordinator }, set: { on in
                Task {
                    // The daemon asks an agent it does not know yet: up to 10 seconds.
                    if on, let agent = CoordinatorMode.agentToAsk(t, providers: store.providers) {
                        MobileToastCenter.shared.show(MobileToast(kind: .info, title: CoordinatorMode.checking(agent), duration: .seconds(15)))
                    }
                    if await store.setCoordinatorMode(threadId: t.id, on: on) {
                        MobileToastCenter.shared.success(CoordinatorMode.confirmation(on))
                    }
                }
            })) {
                Label(CoordinatorMode.title, systemImage: CoordinatorMode.symbol)
            }
            .accessibilityIdentifier("fd.thread.menu.coordinator")
            .disabled(!state.isEnabled)
            if let line = state.line { Text(line) }
        }
    }

    /// Same modes and words as the composer's permission menu; icons from the design review (CORE-3).
    struct Mode { let raw: String; let title: String; let symbol: String }
    static let modes: [Mode] = [
        Mode(raw: "supervised", title: "Supervised", symbol: "checkmark.shield"),
        Mode(raw: "auto_accept_edits", title: "Auto-accept edits", symbol: "shield.lefthalf.filled"),
        Mode(raw: "full_access", title: "Full access", symbol: "exclamationmark.shield.fill"),
    ]
}

/// Bottom of the menu: Computers, Copy Link, Archive, Delete.
struct MobileThreadMenuBottom: View {
    var store: FondationStoreViewModel
    let threadId: String

    private var thread: ThreadSummary? { store.selectedThread?.id == threadId ? store.selectedThread : nil }

    var body: some View {
        if let t = thread {
            // Computers (minimal thread, 2026-12-19): it left the offline capsule, which keeps Retry only.
            Button { MobileScreens.push(.environments) } label: {
                Label("Computers", systemImage: "desktopcomputer")
            }
            .accessibilityIdentifier("fd.thread.menu.computers")
            // The link that MobileThreadB2.openThreadLink opens.
            Button { MobileCopy.copy("fondation://thread/\(t.id)", confirmation: "Link copied") } label: {
                Label("Copy Link", systemImage: "link")
            }
            if !MainChatCenter.shared.owns(t) { leaving(t) } // #28: the daemon refuses both while it is on
        }
    }

    @ViewBuilder private func leaving(_ t: ThreadSummary) -> some View {
            Button {
                Task {
                    let r = await store.archiveThreads([t.id])
                    if r.failures.isEmpty {
                        MobileToastCenter.shared.success("Chat archived")
                    } else {
                        MobileChatsListScreen.reportFailures(r, single: "Could not archive chat",
                                                             plural: { n in "Could not archive \(n) chats" })
                    }
                }
            } label: { Label("Archive", systemImage: "archivebox") }
            .disabled(t.runState.isWorking)
            Button(role: .destructive) { MobileThreadMenuModel.shared.deleting = t } label: {
                Label("Delete", systemImage: "trash")
            }
    }
}

/// Rename alert and delete confirmation of the menu, on the thread screen. Leaves the thread once
/// it is deleted.
struct MobileThreadMenuDialogs: ViewModifier {
    var store: FondationStoreViewModel
    /// The thread this screen shows: only its own dialogs open here.
    let threadId: String?
    @State private var model = MobileThreadMenuModel.shared
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .alert("Rename Chat", isPresented: Binding(get: { threadId != nil && model.renaming?.id == threadId }, set: { if !$0 { model.renaming = nil } })) {
                TextField("Chat title", text: $model.renameText)
                Button("Cancel", role: .cancel) { model.renaming = nil }
                Button("Rename") {
                    let title = model.renameText.trimmingCharacters(in: .whitespaces)
                    if let t = model.renaming, !title.isEmpty { Task { await store.updateThread(threadId: t.id, title: title) } }
                    model.renaming = nil
                }
            }
            .confirmationDialog(model.deleting.map { "Delete \($0.title)?" } ?? "",
                                isPresented: Binding(get: { threadId != nil && model.deleting?.id == threadId }, set: { if !$0 { model.deleting = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let t = model.deleting { delete(t.id) }
                    model.deleting = nil
                }
                Button("Cancel", role: .cancel) { model.deleting = nil }
            } message: {
                Text("This deletes the chat and its history.")
            }
    }

    private func delete(_ id: String) {
        Task {
            if let e = await store.deleteThreadPermanently(id) {
                MobileThreadPRLinks.alert("Could not delete chat", e, retry: { delete(id) })
                return
            }
            if store.selectedThreadId == id {
                store.selectedThreadId = nil
                store.currentPage = nil
            }
            MobileToastCenter.shared.success("Chat deleted")
            dismiss()
        }
    }
}
