import FondationKit
import QuickLook
import SwiftUI
import UIKit

// Écran d'une pièce jointe du brouillon, ouvert en touchant sa puce dans le composer.
// Aligné sur T3 iOS features/files/AttachmentFileScreen.tsx et AttachmentDocumentBody.tsx :
// titre = nom du fichier, sous-titre "Draft attachment · <taille>", menu "File actions"
// (Preview/Table, Source, word wrap, Copy contents/preview, Save or share, Open in file viewer,
// Remove from draft), états File unavailable / Loading file... / Partial file / No preview for this file.

struct MobileAttachmentItem: Identifiable, Equatable {
    let asset: AssetRef
    let draft: Bool
    var id: String { asset.hashBlake3 }
}

/// Pièces jointes de brouillon passées au lancement (tests robot) : -FONDATION_DRAFT_ASSETS '<JSON AssetRef[]>'.
enum MobileDraftSeed {
    static func assets() -> [AssetRef] {
        let raw = ProcessInfo.processInfo.environment["FONDATION_DRAFT_ASSETS"]
            ?? UserDefaults.standard.string(forKey: "FONDATION_DRAFT_ASSETS")
        guard let raw else { return [] }
        // JSON brut ou JSON en base64 (les arguments de lancement passent mal les guillemets).
        guard let data = Data(base64Encoded: raw) ?? raw.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([AssetRef].self, from: data)) ?? []
    }
}

enum MobileAttachmentMode: Equatable { case rendered, source }

@MainActor
struct MobileAttachmentScreen: View {
    let store: FondationStoreViewModel
    @Environment(\.dismiss) private var dismiss
    let item: MobileAttachmentItem
    let onRemove: (() -> Void)?

    /// T3 : aperçu texte limité au premier Mo.
    static let previewLimit = 1_000_000

    @State private var data: Data?
    @State private var fileURL: URL?
    @State private var error: String?
    @State private var loading = false
    @State private var mode: MobileAttachmentMode = .rendered
    @AppStorage("fondation.files.wordWrap") private var wrap = false
    @State private var sharing = false
    @State private var shareItem: MobileShareItem?
    @State private var nativeViewer: NativeState?
    @State private var nativeError: String?
    @State private var toast: String?
    @State private var revision = 0

    enum NativeState { case pending, open, unavailable }

    private var name: String { item.asset.filename }
    private var kind: MobileFileKind { MobileFileKind.of(name) }
    private var needsText: Bool {
        switch kind {
        case .image, .audio, .video, .pdf, .zip, .epub: false
        default: textContent != nil || data == nil
        }
    }

    /// Texte du fichier, limité au premier Mo (nil si binaire).
    private var textContent: (text: String, truncated: Bool)? {
        guard let data else { return nil }
        let truncated = data.count > Self.previewLimit
        let slice = truncated ? data.prefix(Self.previewLimit) : data
        if slice.contains(0) { return nil }
        guard let s = String(data: slice, encoding: .utf8) ?? (truncated ? String(decoding: slice, as: UTF8.self) : nil) else { return nil }
        return (s, truncated)
    }

    private var subtitle: String {
        let size = item.asset.sizeBytes
        if size > 0 {
            return item.draft ? "Draft attachment · \(mobileFileSize(Int(size)))" : "Attachment · \(mobileFileSize(Int(size)))"
        }
        return item.draft ? "Draft attachment" : "Attachment"
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(T3M.screen)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 1) {
                            // [w4] Enregistrement « Raw audio » : titre « Audio » (T3 AttachmentFileScreen).
                            Text(W4RawAudio.displayName(filename: name, mime: item.asset.mime)).font(.system(size: 16, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            Text(subtitle).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { dismiss() }
                    }
                    ToolbarItem(placement: .topBarTrailing) { actionsMenu }
                }
                .overlay(alignment: .bottom) {
                    if let toast { MobileFilesToast(text: toast) { withAnimation { self.toast = nil } } }
                }
        }
        .task(id: revision) { await load() }
        .sheet(item: $shareItem, onDismiss: { sharing = false }) { s in
            MobileFilesShareSheet(items: [s.url]).presentationDetents([.medium, .large])
        }
        .sheet(isPresented: Binding(get: { nativeViewer == .open }, set: { if !$0 { nativeViewer = nil } })) {
            if let fileURL {
                // QLPreviewController dans une feuille n'a pas de bouton de fermeture : Done ajouté.
                MobileQuickLookView(url: fileURL)
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .topLeading) {
                        Button("Done") { nativeViewer = nil }
                            .font(.system(size: 17, weight: .semibold))
                            .padding(.horizontal, 16).padding(.vertical, 14)
                    }
            }
        }
    }

    // MARK: Corps (AttachmentDocumentBody)

    @ViewBuilder
    private var content: some View {
        if let error {
            MobileFilesMessage(title: "File unavailable", detail: error, action: ("Try again", { retry() }))
        } else if let nativeViewer, nativeViewer != .unavailable {
            loadingView("Opening in file viewer...")
        } else if data == nil {
            loadingView("Loading file...")
        } else if needsText, let text = textContent {
            VStack(spacing: 0) {
                if text.truncated {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Partial file").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                        Text("Preview limited to the first 1 MB. Save or share the file to read it in full.")
                            .font(.system(size: 13)).foregroundStyle(T3M.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 12).padding(.top, 8)
                    .accessibilityElement(children: .combine)
                }
                textBody(text.text)
            }
        } else if kind == .image, let data, let img = UIImage(data: data) {
            ScrollView([.vertical, .horizontal]) {
                Image(uiImage: img).resizable().scaledToFit()
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(name)
            }
        } else if kind == .pdf, let data {
            MobilePDFPreview(data: data)
        } else {
            MobileFilesMessage(
                title: "No preview for this file",
                detail: nativeError ?? "No app on this device can show this format. Save or share it to open it elsewhere.",
                action: ("Try again", { openNative() })
            )
        }
    }

    @ViewBuilder
    private func textBody(_ text: String) -> some View {
        if mode == .rendered, case .delimited(let sep) = kind {
            MobileDelimitedPreview(text: text, separator: sep)
        } else if mode == .rendered, kind == .markdown {
            MobileFileMarkdownPreview(text: text, dir: "", onOpenPath: { _ in })
        } else {
            MobileSourceFileSurface(text: text, path: name, wrap: wrap, selectingText: true, onQuote: { _ in })
        }
    }

    private func loadingView(_ message: String) -> some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(message).font(.system(size: 14)).foregroundStyle(T3M.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: Menu "File actions"

    private var actionsMenu: some View {
        Menu {
            if needsText, textContent != nil {
                if kind.hasPreview && kind != .web {
                    Section {
                        Button {
                            mode = .rendered
                        } label: {
                            Label(kind.isDelimited ? "Table" : "Preview",
                                  systemImage: kind.isDelimited ? "tablecells" : "eye")
                            if mode == .rendered { Image(systemName: "checkmark") }
                        }
                        Button { mode = .source } label: {
                            Label("Source", systemImage: "doc.text")
                        }
                    }
                }
                if !(mode == .rendered && kind.hasPreview && kind != .web) {
                    Button(wrap ? "Disable word wrap" : "Enable word wrap", systemImage: "text.alignleft") {
                        wrap.toggle()
                    }
                }
                if let text = textContent {
                    Button(text.truncated ? "Copy preview" : "Copy contents", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = text.text
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        show("Copied")
                    }
                }
            }
            Button(sharing ? "Opening share sheet…" : "Save or share", systemImage: "square.and.arrow.up") {
                share()
            }
            .disabled(sharing || fileURL == nil)
            if !needsText || textContent == nil {
                Button("Open in file viewer", systemImage: "arrow.up.forward.app") { openNative() }
                    .disabled(fileURL == nil)
            }
            if let onRemove {
                Button("Remove from draft", systemImage: "trash", role: .destructive) {
                    onRemove()
                    dismiss()
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("File actions")
    }

    // MARK: Actions

    private func load() async {
        loading = true
        defer { loading = false }
        error = nil
        guard let url = await store.downloadAssetForPreview(item.asset),
              let bytes = try? Data(contentsOf: url) else {
            error = "The file could not be loaded. Reconnect and try again."
            return
        }
        fileURL = url
        data = bytes
        // Formats sans aperçu intégré : ouverture directe dans le visualiseur système (T3 nativeViewerKind).
        if kind == .video || (needsText == false && kind != .image && kind != .pdf) || (kind == .text && textContent == nil) {
            openNative()
        }
    }

    private func retry() {
        data = nil
        fileURL = nil
        error = nil
        revision += 1
    }

    private func openNative() {
        guard let fileURL else { return }
        nativeError = nil
        nativeViewer = .pending
        if QLPreviewController.canPreview(fileURL as NSURL) {
            nativeViewer = .open
        } else {
            nativeViewer = .unavailable
            nativeError = "No app on this device can show this format. Save or share it to open it elsewhere."
        }
    }

    private func share() {
        guard let fileURL else { return }
        sharing = true
        shareItem = MobileShareItem(url: fileURL)
    }

    private func show(_ text: String) {
        withAnimation { toast = text }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation { toast = nil }
        }
    }
}

/// Visualiseur système (QuickLook) pour "Open in file viewer".
struct MobileQuickLookView: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        return UINavigationController(rootViewController: ql)
    }
    func updateUIViewController(_ vc: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
