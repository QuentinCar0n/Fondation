import AppKit
import FondationKit
import SwiftUI

/// Settings > Chat > Screen reader (`Pref.screenReaderAnnouncements`, `Pref.screenReaderWindowTitle`):
/// VoiceOver announcements from the open thread, and its status at the start of the window title
/// (FondationKit `ScreenReaderStatus`).
struct ScreenReaderSupport: ViewModifier {
    let store: FondationStoreViewModel
    @AppStorage(Pref.screenReaderAnnouncements) private var mode = ScreenReaderAnnouncements.status.rawValue
    @AppStorage(Pref.screenReaderWindowTitle) private var statusInTitle = false
    @State private var lastItems: [TurnItem] = []

    private struct Snapshot: Equatable {
        let threadId: String
        let status: String?
        let title: String
        let lastSeq: UInt64
    }

    private var snapshot: Snapshot? {
        guard let t = store.currentPage?.thread else { return nil }
        return Snapshot(threadId: t.id,
                        status: ScreenReaderStatus.status(runKind: t.runState.kind, pendingApprovals: t.pendingApprovals,
                                                          pendingRequestKind: t.pendingRequestKind),
                        title: t.title, lastSeq: t.lastSeq)
    }

    private var windowTitle: String {
        guard statusInTitle, let s = snapshot else { return "Fondation" }
        return ScreenReaderStatus.windowTitle(status: s.status, threadTitle: s.title)
    }

    func body(content: Content) -> some View {
        content
            .background(WindowTitleSetter(title: windowTitle))
            .onChange(of: snapshot) { old, new in
                let items = store.currentPage?.items ?? []
                defer { lastItems = items }
                guard let old, let new, old.threadId == new.threadId, NSWorkspace.shared.isVoiceOverEnabled else { return }
                let said = ScreenReaderStatus.announcements(oldStatus: old.status, newStatus: new.status, oldItems: lastItems,
                                                            newItems: items, mode: ScreenReaderAnnouncements(stored: mode))
                for text in said.suffix(4) {
                    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                         userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
                }
            }
    }
}

/// Sets the title of the window that hosts it (read by VoiceOver, Mission Control and the Window menu).
private struct WindowTitleSetter: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let title = title
        DispatchQueue.main.async {
            if let w = view.window, w.title != title { w.title = title }
        }
    }
}
