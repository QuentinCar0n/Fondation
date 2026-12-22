import AppKit
import FondationKit
import SwiftUI

/// Brouillons par thread : le texte et les pièces jointes non envoyés d'un
/// thread survivent à la navigation et au relancement. La ligne du thread porte alors un crayon
/// « Unsent draft » tant qu'il n'est pas ouvert (`useThreadHasUnsentDraft(isRouteThread ? null : ref)`).
@MainActor
final class ThreadDraftStore: ObservableObject {
    static let shared = ThreadDraftStore()
    /// Pièces jointes du brouillon de nouveau thread (son texte reste dans `savedDraft` du shell).
    static let newThreadKey = "__new_thread__"

    struct Draft: Codable, Equatable {
        var text: String
        var attachments: [AssetRef]
        var hasContent: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty }
    }

    @Published private(set) var drafts: [String: Draft]
    private let key = "fondation.threadDrafts.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let d = try? JSONDecoder().decode([String: Draft].self, from: data) {
            drafts = d
        } else {
            drafts = [:]
        }
    }

    func hasDraft(_ threadId: String) -> Bool { drafts[threadId]?.hasContent == true }
    func attachments(_ threadId: String) -> [AssetRef] { drafts[threadId]?.attachments ?? [] }

    /// Range le contenu du composer du thread quitté ; un composer vide efface le brouillon.
    func save(threadId: String, text: String, attachments: [AssetRef]) {
        let d = Draft(text: text, attachments: attachments)
        if d.hasContent { drafts[threadId] = d } else { drafts.removeValue(forKey: threadId) }
        persist()
    }

    /// Rend (et retire) le brouillon du thread ouvert : il revit dans le composer.
    func take(threadId: String) -> Draft? {
        guard let d = drafts.removeValue(forKey: threadId) else { return nil }
        persist()
        return d
    }

    /// Threads supprimés ou archivés : leurs brouillons ne doivent pas s'accumuler.
    func prune(keeping ids: Set<String>) {
        let before = drafts.count
        drafts = drafts.filter { ids.contains($0.key) }
        if drafts.count != before { persist() }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(drafts) { defaults.set(data, forKey: key) }
    }
}

/// Crayon (`draftPenClassName` : `size-3 text-warning-foreground`) avec l'infobulle « Unsent draft ».
struct UnsentDraftIndicator: View {
    var body: some View {
        Image(systemName: "square.and.pencil")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(FondationPalette.amber)
            .help("Unsent draft")
            .accessibilityLabel("Unsent draft")
            .accessibilityAddTraits(.isImage)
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
                                    description: "Drop files on a thread to attach them.")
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
            Image(systemName: "folder.badge.plus").font(.system(size: 18)).foregroundStyle(FStyle.textMuted(scheme))
            Text("Drop folders to add projects").font(.system(size: 13)).foregroundStyle(FStyle.text(scheme))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FStyle.accent(scheme).opacity(0.7), lineWidth: 1))
        .padding(6)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
