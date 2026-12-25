import AppKit
import FondationKit
import SwiftUI

/// Crayon (`draftPenClassName` : `size-3 text-warning-foreground`) avec l'infobulle « Unsent draft ».
/// It reads the drafts itself (ComposerDraftStore): a draft that appears or goes redraws only its pencil.
struct UnsentDraftIndicator: View {
    let threadId: String
    var body: some View {
        if MessageOutbox.shared.holdsUnsent(threadId) { // before a draft: it was meant to leave (#16)
            Image(systemName: "exclamationmark.circle")
                .glyphFont(10, weight: .medium)
                .foregroundStyle(FStyle.stop)
                .help("Not sent")
                .accessibilityLabel("Not sent")
                .accessibilityAddTraits(.isImage)
        } else if ComposerDraftStore.shared.hasDraft(threadId) {
            Image(systemName: "square.and.pencil")
                .glyphFont(10, weight: .medium)
                .foregroundStyle(FondationPalette.amber)
                .help("Unsent draft")
                .accessibilityLabel("Unsent draft")
                .accessibilityAddTraits(.isImage)
        }
    }
}

/// Single and double click on a sidebar row from one gesture. A second `onTapGesture(count: 2)` beside
/// the click held every click for the double-click delay (about 0.5 s) before the chat opened, and lost
/// it when the row changed meanwhile (the chat asks a question).
@MainActor enum SidebarClick {
    /// The click being handled is the second of a double click. `clickCount` traps on other events.
    static var isDouble: Bool {
        guard let e = NSApp.currentEvent, e.type == .leftMouseUp || e.type == .leftMouseDown else { return false }
        return e.clickCount == 2
    }
}

/// Dépôt de fichiers sur la sidebar.
enum SidebarFileDrop {
    /// Fichiers (pas des dossiers) lâchés hors d'une ligne de thread : l'app rappelle où les déposer.
    @MainActor private static var lastToast = Date.distantPast
    @MainActor static func toastFilesNotProjects() {
        // Un dépôt de plusieurs fichiers ne donne qu'un toast.
        guard Date().timeIntervalSince(lastToast) > 1 else { return }
        lastToast = Date()
        _ = ToastCenter.shared.show(.info, "Only folders can be added as projects",
                                    description: "Drop files on a chat to attach them.")
    }

    static func hasFiles(_ providers: [NSItemProvider]) -> Bool {
        providers.contains { $0.hasItemConformingToTypeIdentifier("public.file-url") }
    }

    /// Fichiers lâchés sur une ligne de thread : ouvrir le thread, puis les joindre à son composer une
    /// fois la navigation faite.
    @MainActor static func attach(_ providers: [NSItemProvider], open: @escaping @MainActor () -> Void) -> Bool {
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier("public.file-url") }
        guard !files.isEmpty else { return false }
        open()
        for p in files {
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    NotificationCenter.default.post(name: .fondationAttachFileToChat, object: url)
                }
            }
        }
        return true
    }
}

private struct FocusedOnAppear: ViewModifier {
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content.focused($focused).onAppear { focused = true }
    }
}

extension View {
    /// A field that takes the keyboard as soon as it shows.
    func focusedOnAppear() -> some View { modifier(FocusedOnAppear()) }
}

/// Pendant le survol d'un glisser de fichiers, la sidebar affiche « Drop folders to
/// add projects » dans un cadre teinté.
struct SidebarFolderDropOverlay: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "folder.badge.plus").glyphFont(18).foregroundStyle(FStyle.textMuted(scheme))
            Text("Drop folders to add projects").textFont(13).foregroundStyle(FStyle.text(scheme))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FStyle.accent(scheme).opacity(0.7), lineWidth: 1))
        .padding(6)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
