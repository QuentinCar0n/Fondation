import FondationKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// [wave19] iOS QuestionAttachments.tsx : la réponse libre d'une question accepte des fichiers.
// - bouton « Add attachment » (menu Photo Library / Choose Files, ComposerAttachmentButton) ;
// - bande des pièces jointes (« Remove <nom> ») ;
// - collage d'images dans le champ (useNativePaste) ;
// - erreurs : « Could not attach file » (« Too many attachments. » ou la raison) et « Could not paste image »
//   (raison de lecture, puis « Too many attachments. » quand des images ne tiennent plus).
// Les fichiers partent avec la réponse (respond_user_input.attachments, attachmentsByQuestionId).
// Réglage de test (Debug) : FONDATION_TEST_MAX_ATTACHMENTS abaisse la limite de 100.

enum MobileWave19QuestionAttachmentsHook {
    /// Champ fourni à la carte de question (FondationKit) par l'environnement.
    @MainActor static func field(store: FondationStoreViewModel) -> QuestionAnswerFieldBuilder {
        { requestId, placeholder, text, disabled in
            AnyView(MobileWave19QuestionAnswerField(store: store, requestId: requestId, placeholder: placeholder, text: text, disabled: disabled))
        }
    }

    static var limit: Int {
        #if DEBUG
        if let raw = UserDefaults.standard.string(forKey: "FONDATION_TEST_MAX_ATTACHMENTS"), let n = Int(raw) { return max(0, n) }
        #endif
        return QuestionAnswerAttachments.maxAttachments
    }
}

struct MobileWave19QuestionAnswerField: View {
    let store: FondationStoreViewModel
    let requestId: String
    let placeholder: String
    @Binding var text: String
    let disabled: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var drafts = QuestionAnswerAttachments.shared
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var failure: (title: String, message: String)?

    private var attachments: [AssetRef] { drafts.attachments(requestId) }

    var body: some View {
        let typed = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Same shape as the option rows and the "Other" field of a form (QuestionFormCard).
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments, id: \.hashBlake3) { file in chip(file) }
                    }
                    .padding(.vertical, 7) // a scroll view takes no touch out of its frame: 44 pt for the cross
                }
                .padding(.vertical, -7)
            }
            HStack(alignment: .center, spacing: 0) {
                Menu {
                    Button { showPhotos = true } label: { Label("Photo Library", systemImage: "photo") }
                    Button { showFiles = true } label: { Label("Choose Files", systemImage: "folder") }
                } label: {
                    Group {
                        if drafts.isUploading(requestId) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "plus").glyphFont(15, weight: .semibold).foregroundStyle(MStyle.fg)
                        }
                    }
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
                }
                .disabled(disabled)
                .accessibilityLabel(drafts.isUploading(requestId) ? "Preparing attachment" : "Add attachment")
                // The hidden text gives the height: the placeholder, then up to five lines of the answer.
                Text(typed ? text : placeholder)
                    .font(.body).lineLimit(5).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .hidden().accessibilityHidden(true)
                    .overlay {
                        MobilePasteTextField(text: $text, placeholder: placeholder, focusOnAppear: false) { result in
                            pasted(result)
                        }
                    }
                    .padding(.vertical, 12)
                    .padding(.trailing, 14)
                    .disabled(disabled)
            }
            .background(shape.fill(FStyle.pill(scheme).opacity(0.55)))
            .overlay(shape.strokeBorder(typed ? MStyle.primary.opacity(0.7) : FStyle.border(scheme), lineWidth: 1))
        }
        .onAppear {
            #if DEBUG
            MobilePasteFixture.installIfRequested() // preuve robot : FONDATION_PASTE_FIXTURE broken|image
            #endif
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 10, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            prepare { await pickPhotos(items) }
        }
        .sheet(isPresented: $showFiles) {
            MobileDocumentPicker { urls in prepare { await pickFiles(urls) } }
                .ignoresSafeArea()
                .presentationDetents([.medium, .large])
        }
        .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure?.message ?? "") }
    }

    private func chip(_ file: AssetRef) -> some View {
        HStack(spacing: 6) {
            Image(systemName: file.mime.hasPrefix("image/") ? "photo" : "doc").glyphFont(12)
            Text(file.filename).textFont(13).lineLimit(1)
            Button { drafts.remove(requestId, hash: file.hashBlake3) } label: {
                Image(systemName: "xmark").glyphFont(10, weight: .bold)
                    .frame(minWidth: 14, minHeight: 14)
            }
            .iconTouch(14)
            .disabled(disabled)
            .accessibilityLabel("Remove \(file.filename)")
        }
        .foregroundStyle(MStyle.fg)
        .padding(.horizontal, 10)
        .frame(minHeight: 30)
        .background(MStyle.groupedCard, in: Capsule())
    }

    private func prepare(_ operation: @escaping @MainActor () async -> Void) {
        drafts.beginUpload(requestId)
        Task {
            defer { drafts.endUpload(requestId) }
            await operation()
        }
    }

    private var room: Int { max(0, MobileWave19QuestionAttachmentsHook.limit - attachments.count) }

    /// Envoie au démon puis ajoute au brouillon ; renvoie (refusés par la limite, erreur d'envoi).
    private func add(_ files: [(name: String, mime: String, data: Data)]) async -> (rejected: Int, error: String?) {
        let fitting = Array(files.prefix(room))
        var rejected = files.count - fitting.count
        var error: String?
        for f in fitting {
            if let ref = await store.uploadAttachment(filename: f.name, mime: f.mime, data: f.data) {
                rejected += drafts.append(requestId, [ref], limit: MobileWave19QuestionAttachmentsHook.limit)
            } else {
                error = "The upload failed. Check the connection and try again."
            }
        }
        return (rejected, error)
    }

    private func pickPhotos(_ items: [PhotosPickerItem]) async {
        var files: [(name: String, mime: String, data: Data)] = []
        for (i, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let type = item.supportedContentTypes.first ?? .jpeg
            let ext = type.preferredFilenameExtension ?? "jpg"
            files.append(("image-\(i + 1).\(ext)", type.preferredMIMEType ?? "image/jpeg", data))
        }
        let r = await add(files)
        if r.error != nil || r.rejected > 0 { failure = ("Could not attach file", r.error ?? "Too many attachments.") }
    }

    private func pickFiles(_ urls: [URL]) async {
        var files: [(name: String, mime: String, data: Data)] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                failure = ("Could not attach file", "Try again.")
                return
            }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            files.append((url.lastPathComponent, mime, data))
        }
        let r = await add(files)
        if r.error != nil || r.rejected > 0 { failure = ("Could not attach file", r.error ?? "Too many attachments.") }
    }

    private func pasted(_ result: MobilePastedImages.Result) {
        guard !disabled else { return }
        prepare {
            let files = result.images.enumerated().map { (name: "pasted-image-\($0.offset + 1).png", mime: "image/png", data: $0.element) }
            let r = files.isEmpty ? (rejected: 0, error: nil) : await add(files)
            // Erreurs de lecture puis « Too many attachments. », séparées par une ligne vide.
            let problems = [result.error, r.error, r.rejected > 0 ? "Too many attachments." : nil].compactMap { $0 }
            if !problems.isEmpty { failure = ("Could not paste image", problems.joined(separator: "\n\n")) }
        }
    }
}
