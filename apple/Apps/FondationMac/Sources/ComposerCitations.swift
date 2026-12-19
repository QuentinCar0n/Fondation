import AppKit
import FondationKit
import SwiftUI
import AVFoundation

/// Puces de citation au-dessus du composer (T3 : `data-assistant-citation-chip`).
struct ComposerCitationChips: View {
    @Bindable var cx: ComposerExtras

    var body: some View {
        if !cx.citations.isEmpty {
            HStack(spacing: 6) {
                ForEach($cx.citations) { $c in
                    CitationChip(citation: $c, onRemove: { cx.citations.removeAll { $0.id == c.id } },
                                 onSaveAndSend: { cx.sendNow() })
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
        }
    }
}

private struct CitationChip: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var citation: ComposerCitation
    let onRemove: () -> Void
    let onSaveAndSend: () -> Void
    @State private var editing = false
    @State private var showText = false

    var body: some View {
        HStack(spacing: 4) {
            Button { showText.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "quote.opening").font(.system(size: 10, weight: .semibold))
                    Text(citation.label).lineLimit(1).truncationMode(.tail).frame(maxWidth: 200, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View cited assistant text: \(citation.label)")
            .popover(isPresented: $showText, arrowEdge: .top) {
                ScrollView { Text(citation.text).textSelection(.enabled).padding(12).frame(maxWidth: 360, alignment: .leading) }
                    .frame(maxHeight: 240)
            }
            Button { editing = true } label: {
                Image(systemName: citation.comment.isEmpty ? "text.bubble" : "text.bubble.fill").font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(citation.comment.isEmpty ? "Add comment to citation" : "Edit citation comment")
            .help(citation.comment.isEmpty ? "Add comment to citation" : "Edit citation comment")
            .popover(isPresented: $editing, arrowEdge: .top) {
                CitationCommentEditor(initial: citation.comment,
                                      onSave: { citation.comment = $0; editing = false },
                                      onSaveAndSend: { citation.comment = $0; editing = false; onSaveAndSend() },
                                      onCancel: { editing = false })
            }
            Button(action: onRemove) { T3Icon(name: .x, size: 10, color: T3.fgMuted(scheme)) }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove citation")
        }
        .font(.system(size: 12))
        .foregroundStyle(T3.fg(scheme))
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(T3.cardBorder(scheme), lineWidth: 1))
    }
}

/// Éditeur T3 du commentaire de citation : Entrée enregistre, ⌘Entrée enregistre et envoie,
/// ⇧Entrée insère une ligne ; Cancel, Save ("Shorten comment" au-delà de la limite).
struct CitationCommentEditor: View {
    @Environment(\.colorScheme) private var scheme
    @State private var draft: String
    let onSave: (String) -> Void
    let onSaveAndSend: (String) -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Bool

    init(initial: String, onSave: @escaping (String) -> Void, onSaveAndSend: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        _draft = State(initialValue: initial)
        self.onSave = onSave
        self.onSaveAndSend = onSaveAndSend
        self.onCancel = onCancel
    }

    private var tooLong: Bool { draft.count > ComposerCitation.maxComment }
    private var value: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text("Add an optional comment...").foregroundStyle(T3.fgMuted(scheme)).padding(.top, 1).padding(.leading, 5)
                }
                TextEditor(text: $draft)
                    .scrollContentBackground(.hidden)
                    .focused($focused)
                    .accessibilityLabel("Comment on selected text")
                    .help("Enter to save the citation comment; Command/Ctrl+Enter to save and send; Shift+Enter for a new line.")
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) { return .ignored }
                        guard !tooLong else { return .handled }
                        if press.modifiers.contains(.command) { onSaveAndSend(value) } else { onSave(value) }
                        return .handled
                    }
            }
            .font(.system(size: 13))
            .frame(width: 320, height: 84)
            if tooLong {
                Text("Comments can contain up to \(ComposerCitation.maxComment) characters.")
                    .font(.system(size: 11)).foregroundStyle(T3.removed)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(tooLong ? "Shorten comment" : "Save") { onSave(value) }
                    .disabled(tooLong)
                    .fAccentProminentButton(glass: false)
            }
        }
        .padding(12)
        .onAppear { focused = true }
    }
}

// MARK: - Actions des liens de fichier et des médias (T3 MarkdownFileLink, MediaActions)

/// Exécute les commandes publiées par FondationKit (`FileLinkCommands.post`) : menu d'un lien de
/// fichier dans une réponse et menu d'une image. Les commandes qui agissent sur la machine
/// (Reveal in Finder, Download, Save image) passent par les API système habituelles.
@MainActor enum FileLinkCommandHandler {
    static func handle(_ note: Notification, store: FondationStoreViewModel,
                       openFile: @escaping (String) -> Void, openDiff: @escaping () -> Void,
                       openBrowser: @escaping () -> Void) {
        guard let info = note.object as? [String: String], let raw = info["command"],
              let cmd = FileLinkCommand(rawValue: raw), let path = info["path"] else { return }
        let root = store.activeProject?.rootPath ?? ""
        let url = URL(string: path)
        let full: String = {
            if let url, url.isFileURL { return url.path(percentEncoded: false) }
            if path.hasPrefix("/") || root.isEmpty { return path }
            return (root as NSString).appendingPathComponent(path)
        }()
        let relative = !root.isEmpty && full.hasPrefix(root + "/") ? String(full.dropFirst(root.count + 1)) : full
        let pb = NSPasteboard.general
        // T3 MarkdownFileLink / ChatMarkdown : chaque échec donne un toast titré par l'action.
        let remote = url?.scheme?.hasPrefix("http") == true
        let exists = remote || FileManager.default.fileExists(atPath: full)
        let machine = Host.current().localizedName ?? "this Mac"
        let notFound = "The file was not found on \(machine) at \(full)."
        switch cmd {
        case .open, .openInFileViewer:
            guard exists else { ToastCenter.shared.show(.error, "Unable to open file", description: notFound); return }
            openFile(full)
        case .openDiff: openDiff()
        case .openInBrowser:
            guard exists else { ToastCenter.shared.show(.error, "Unable to open in browser", description: notFound); return }
            NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: URL(fileURLWithPath: full))
            openBrowser()
        case .previewMedia:
            guard exists else { ToastCenter.shared.show(.error, "Media unavailable", description: notFound); return }
            NotificationCenter.default.post(name: .fondationPreviewMedia, object: URL(fileURLWithPath: full).absoluteString)
        case .reveal:
            guard exists else { ToastCenter.shared.show(.error, "Unable to reveal file", description: notFound); return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: full)])
        case .download, .saveMedia: save(from: url?.scheme?.hasPrefix("http") == true ? url! : URL(fileURLWithPath: full))
        case .copyRelativePath:
            pb.clearContents()
            if !pb.setString(relative, forType: .string) { ToastCenter.shared.show(.error, "Failed to copy relative path") }
        case .copyFullPath:
            pb.clearContents()
            if !pb.setString(full, forType: .string) { ToastCenter.shared.show(.error, "Failed to copy full path") }
        case .copyURL: pb.clearContents(); pb.setString(path, forType: .string)
        case .copyImage:
            Task {
                let src = url?.scheme?.hasPrefix("http") == true ? url! : URL(fileURLWithPath: full)
                guard let data = try? await data(from: src), let img = NSImage(data: data) else {
                    ToastCenter.shared.show(.error, "Could not copy image"); return
                }
                pb.clearContents(); pb.writeObjects([img])
            }
        case .addToChat:
            NotificationCenter.default.post(name: .fondationAttachFileToChat, object: URL(fileURLWithPath: full))
        }
    }

    private static func data(from url: URL) async throws -> Data {
        if url.isFileURL { return try Data(contentsOf: url) }
        return try await DaemonClient.shared.data(from: url).0
    }

    private static func save(from src: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = src.lastPathComponent.isEmpty ? "download" : src.lastPathComponent
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        Task {
            do {
                let d = try await data(from: src)
                try d.write(to: dest)
            } catch {
                ToastCenter.shared.show(.error, "Could not download file", description: error.localizedDescription)
            }
        }
    }
}

extension Notification.Name {
    /// Objet : URL d'un fichier à joindre au composer visible ("Add to chat" de l'aperçu d'image).
    static let fondationAttachFileToChat = Notification.Name("fondation.composer.attachFile")
}
