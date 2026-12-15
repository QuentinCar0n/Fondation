import FondationKit
import SwiftUI
import UIKit

// [ios-screens] T3 iOS ComposerContextSheet.tsx, ComposerContextAttachment.tsx, ComposerEditor.tsx :
// feuille d'un élément de contexte du brouillon ou d'un message envoyé, section pièce jointe
// ("Preview <nom>", "Open or share attachment" / "Opening attachment…", erreurs), et collage de
// contexte copié ("Could not paste context", "Some context is unavailable").
// Modèle et lien : FondationKit/ScreensComposerContext.swift.

struct MobileScreensContextTarget: Identifiable {
    let id = UUID()
    let reference: ComposerContextRecord.Reference
    /// nil : contexte d'un message envoyé (lecture seule).
    var onRemove: (() -> Void)?
}

struct MobileScreensContextSheet: View {
    let store: FondationStoreViewModel
    let target: MobileScreensContextTarget
    /// Pièces jointes du brouillon (aperçu local).
    var draftAssets: [AssetRef] = []
    var onOpenThread: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var openFailed = false

    private var record: ComposerContextRecord? { target.reference.record }

    private var title: String {
        guard let r = record else { return "Context" }
        if r.kind == "terminal", let t = r.terminalLabel { return t }
        return r.displayLabel
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let r = record, r.kind == "terminal", let a = r.lineStart, let b = r.lineEnd {
                        Text("Lines \(a)–\(b)").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    }
                    if record == nil {
                        Text("Context unavailable. The reference was copied without its payload. Copy it again from the original message or remove it.")
                            .foregroundStyle(T3M.fg)
                    } else if let r = record, r.isUnsupported {
                        Text("This context type is not supported by this version of the app. Its payload will be preserved when sent.")
                            .foregroundStyle(T3M.fg)
                    } else if let r = record {
                        if r.unavailable == true {
                            Text("This reference is unavailable. Reconnect to the source environment and copy it again.")
                                .font(.system(size: 14)).foregroundStyle(T3M.warning)
                        }
                        fields(r)
                    }
                    if let r = record, r.isAttachment {
                        MobileScreensContextAttachment(store: store, record: r,
                                                       local: draftAssets.first { $0.hashBlake3 == r.attachmentHash })
                    }
                    if let r = record, r.kind == "review-comment", let url = r.prUrl, url.lowercased().hasPrefix("http"), let u = URL(string: url) {
                        Button {
                            // T3 : hors connexion, « Could not open pull request » / « Try again when connected. »
                            guard store.isConnected else { openFailed = true; return }
                            UIApplication.shared.open(u)
                        } label: {
                            Text("Open pull request").foregroundStyle(T3M.fg)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                                .background(T3M.card, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(.isLink)
                        .alert("Could not open pull request", isPresented: $openFailed) { Button("OK", role: .cancel) {} } message: { Text("Try again when connected.") }
                    }
                    if let onRemove = target.onRemove {
                        secondaryButton("Remove from draft") { onRemove(); dismiss() }
                    }
                }
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 24)
            }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
    }

    @ViewBuilder private func fields(_ r: ComposerContextRecord) -> some View {
        switch r.kind {
        case "terminal":
            ScrollView(.horizontal) {
                Text(r.text ?? "").font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(T3M.fg).padding(12)
            }
            .background(Color.black, in: RoundedRectangle(cornerRadius: 12))
        case "review-comment":
            if let n = r.prNumber {
                field("#\(n) · \(r.prIsDraft == true ? "draft" : (r.prState ?? "open").lowercased())", "\(r.prTitle ?? "")\n\(r.prHead ?? "") → \(r.prBase ?? "")")
            }
            field("Path", r.path, code: true)
            field("Comment", r.comment)
            field("Code", r.text, code: true)
        case "preview-annotation":
            field("Page", r.pageTitle ?? r.pageUrl)
            field("URL", r.pageUrl)
            field("Comment", r.comment)
            field("Selection", r.targetSummary)
            field("Requested changes", r.styleChanges?.joined(separator: "\n"))
            elementFields(r)
        case "element":
            field("Page", r.pageUrl)
            elementFields(r)
        case "image", "file":
            field("File", [r.mimeType, r.sizeBytes.map { mobileFileSize($0) }].compactMap { $0 }.joined(separator: " · "))
        case "mention":
            field("Path", r.path, code: true)
        case "thread":
            field("Thread", r.title)
            if let onOpenThread, let tid = r.threadId, r.unavailable != true {
                secondaryButton("Open thread") { dismiss(); onOpenThread(tid) }
            }
        case "environment":
            field("Machine", r.label)
        case "skill":
            field("Skill", r.name)
            field("Description", r.skillDescription ?? "No description is available for this skill.")
            // [wave19] T3 ComposerContextSheet onOpenSkill : « View instructions » quand le skill a un fichier.
            if let name = r.name, let path = MarkdownSkillReferences.instructionsPath(name) {
                secondaryButton("View instructions") {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { FileLinkCommands.post(.openInFileViewer, path: path) }
                }
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private func elementFields(_ r: ComposerContextRecord) -> some View {
        field("Element", r.elementName)
        field("Selector", r.selector, code: true)
        field("Source", r.sourceLocation, code: true)
        field("HTML", r.htmlPreview, code: true)
        field("Styles", r.styles, code: true)
    }

    @ViewBuilder private func field(_ label: String, _ value: String?, code: Bool = false) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.system(size: 12)).foregroundStyle(T3M.muted)
                Text(value).font(code ? .system(size: 14, design: .monospaced) : .system(size: 16))
                    .foregroundStyle(T3M.fg).textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func secondaryButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
                .frame(maxWidth: .infinity).frame(height: 44)
                .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}

/// ComposerContextAttachment : aperçu et ouverture d'une pièce jointe référencée.
struct MobileScreensContextAttachment: View {
    let store: FondationStoreViewModel
    let record: ComposerContextRecord
    /// Pièce jointe du brouillon (même empreinte), sinon lue sur la machine.
    let local: AssetRef?

    @State private var imageURL: URL?
    @State private var failed = false
    @State private var sharing = false
    @State private var shareURL: MobileShareItem?
    @State private var previewOpen = false
    @State private var alertMessage: String?

    private var asset: AssetRef? {
        if let local { return local }
        let json: [String: Any] = ["hash_blake3": record.attachmentHash ?? "", "filename": record.name ?? "attachment",
                                   "mime": record.mimeType ?? "application/octet-stream", "size_bytes": record.sizeBytes ?? 0]
        guard let d = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(AssetRef.self, from: d)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if record.kind == "image", let imageURL, let ui = UIImage(contentsOfFile: imageURL.path) {
                Button { previewOpen = true } label: {
                    Image(uiImage: ui).resizable().scaledToFit().frame(maxWidth: .infinity).frame(height: 280)
                        .accessibilityLabel(record.name ?? "")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \(record.name ?? "")")
            }
            if failed {
                Text(local == nil && record.unavailable != true ? "Attachment unavailable. Reconnect and try again."
                     : "The local file is unavailable. Attach it again.")
                    .foregroundStyle(T3M.muted)
            }
            Button { Task { await share() } } label: {
                HStack(spacing: 8) {
                    if sharing { ProgressView().controlSize(.small) }
                    Text(sharing ? "Opening attachment…" : "Open or share attachment")
                }
                .font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
                .frame(maxWidth: .infinity).frame(height: 44)
                .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .disabled(sharing)
        }
        .task(id: record.attachmentHash) {
            guard record.kind == "image", let asset else { return }
            if let url = await store.downloadAssetForPreview(asset) { imageURL = url } else { failed = true }
        }
        .task(id: "probe-\(record.attachmentHash ?? "")") {
            guard record.kind != "image", let asset else { return }
            failed = await store.downloadAssetForPreview(asset) == nil
        }
        .sheet(item: $shareURL) { s in MobileFilesShareSheet(items: [s.url]) }
        .fullScreenCover(isPresented: $previewOpen) {
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                if let imageURL, let ui = UIImage(contentsOfFile: imageURL.path) {
                    Image(uiImage: ui).resizable().scaledToFit().accessibilityLabel(record.name ?? "")
                }
                Button { previewOpen = false } label: { Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).padding(16) }
                    .accessibilityLabel("Close")
            }
        }
        .alert("Could not open attachment", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(alertMessage ?? "") }
    }

    private func share() async {
        guard !sharing else { return }
        sharing = true
        defer { sharing = false }
        if let s = UserDefaults.standard.string(forKey: "FONDATION_CONTEXT_SLOW"), let n = Double(s) {
            try? await Task.sleep(for: .seconds(n)) // test : laisse voir "Opening attachment…"
        }
        guard let asset, let url = await store.downloadAssetForPreview(asset) else {
            alertMessage = "Reconnect to the environment and try again."
            return
        }
        shareURL = MobileShareItem(url: url)
    }
}

/// Collage dans le composer : liens de contexte du texte collé recréés en puces.
@MainActor
enum MobileScreensContextPaste {
    /// Limite T3 PROVIDER_SEND_TURN_MAX_ATTACHMENTS (pièces jointes et contextes du brouillon).
    static let limit = 100

    struct Outcome {
        var text: String
        var records: [ComposerContextRecord.Reference]
        var alert: (title: String, message: String)?
    }

    /// `inserted` : texte nouvellement collé. nil si rien à importer.
    static func importPasted(previous: String, next: String, existing: Int, environmentId: String?,
                             assetExists: (String) -> Bool) -> Outcome? {
        guard next.count > previous.count, next.contains("](fondation-context://v1/") else { return nil }
        let collected = ComposerContextRecord.collect(next)
        guard !collected.references.isEmpty else { return nil }
        if existing + collected.references.count > limit {
            return Outcome(text: previous, records: [],
                           alert: ("Could not paste context", "Remove some attachments or context items from the draft, then paste again."))
        }
        if collected.references.allSatisfy({ $0.record == nil }) && collected.rest.isEmpty {
            return Outcome(text: previous, records: [], alert: ("Could not paste context", "Try copying again."))
        }
        var records: [ComposerContextRecord.Reference] = []
        var failures = 0
        var skippedThreads: [String] = []
        for ref in collected.references {
            guard var r = ref.record else {
                records.append(ref)
                failures += 1
                continue
            }
            if r.kind == "thread", let env = r.environmentId, let here = environmentId, env != here {
                r.unavailable = true
                skippedThreads.append(r.title ?? "Thread")
            } else if r.isAttachment, let h = r.attachmentHash, !assetExists(h) {
                r.unavailable = true
                failures += 1
            }
            records.append(.init(contextId: r.contextId, record: r))
        }
        var warnings: [String] = []
        if failures > 0 {
            warnings.append("Some attachments could not be copied. Reconnect to the source environment and copy them again.")
        }
        if !skippedThreads.isEmpty {
            let titles = skippedThreads.map { "\"\($0)\"" }.joined(separator: ", ")
            warnings.append(skippedThreads.count == 1 ? "\(titles) is on another machine." : "\(titles) are on another machine.")
        }
        let alert = warnings.isEmpty ? nil
            : (title: "Some context is unavailable", message: (warnings + ["Those references are marked unavailable."]).joined(separator: "\n\n"))
        return Outcome(text: collected.rest, records: records, alert: alert)
    }

    /// Ids des références de pièce jointe que la machine ne sert pas.
    static func missingAttachments(store: FondationStoreViewModel, refs: [ComposerContextRecord.Reference], local: [AssetRef]) async -> Set<String> {
        var out = Set<String>()
        for ref in refs {
            guard let r = ref.record, r.isAttachment, r.unavailable != true, let h = r.attachmentHash,
                  !local.contains(where: { $0.hashBlake3 == h }) else { continue }
            let json: [String: Any] = ["hash_blake3": h, "filename": r.name ?? "attachment", "mime": r.mimeType ?? "application/octet-stream", "size_bytes": r.sizeBytes ?? 0]
            guard let d = try? JSONSerialization.data(withJSONObject: json), let asset = try? JSONDecoder().decode(AssetRef.self, from: d) else { continue }
            if await store.downloadAssetForPreview(asset) == nil { out.insert(ref.contextId) }
        }
        return out
    }

    /// Texte copié depuis les puces du brouillon (clipboardFragment).
    static func fragment(_ refs: [ComposerContextRecord.Reference]) -> String {
        refs.map(serialize).joined(separator: "\n")
    }

    /// Lien d'une référence ; sans charge, le lien garde seulement l'id.
    static func serialize(_ ref: ComposerContextRecord.Reference) -> String {
        ref.record?.serialized ?? "[Context: unavailable](fondation-context://v1/\(ref.contextId))"
    }

    /// Test robot : -FONDATION_CONTEXT_FIXTURE 1 remplit le brouillon d'un élément de chaque type.
    static func fixture(environmentId: String, threadId: String?) -> [ComposerContextRecord.Reference] {
        var term = ComposerContextRecord(kind: "terminal")
        term.terminalLabel = "Terminal 1"; term.lineStart = 12; term.lineEnd = 14
        term.text = "$ cargo test\n   Compiling fondation v0.1.0\ntest result: ok. 42 passed"
        var review = ComposerContextRecord(kind: "review-comment")
        review.path = "src/lib.rs"; review.comment = "Handle the empty case."; review.text = "fn parse(s: &str) -> Option<u32>"
        review.prNumber = 42; review.prTitle = "Fix parser"; review.prState = "open"; review.prHead = "fix/parser"; review.prBase = "main"
        var thread = ComposerContextRecord(kind: "thread")
        thread.title = "Investigate flaky test"; thread.threadId = threadId; thread.environmentId = environmentId
        var skill = ComposerContextRecord(kind: "skill")
        skill.name = "deploy"
        var mention = ComposerContextRecord(kind: "mention")
        mention.path = "Sources/App/Main.swift"
        var env = ComposerContextRecord(kind: "environment")
        env.label = "Build box"
        var annotation = ComposerContextRecord(kind: "preview-annotation")
        annotation.pageTitle = "Pricing"; annotation.pageUrl = "http://localhost:5173/pricing"; annotation.comment = "Make this bigger"
        annotation.targetSummary = "button.cta"; annotation.styleChanges = ["font-size: 18px", "padding: 12px 20px"]
        annotation.elementName = "CallToAction"; annotation.selector = "main > section .cta"
        annotation.htmlPreview = "<button class=\"cta\">Start</button>"; annotation.styles = ".cta { font-size: 14px; }"
        annotation.sourceLocation = "CallToAction\nsrc/Pricing.tsx:42:7"
        var image = ComposerContextRecord(kind: "image")
        image.name = "screenshot.png"; image.mimeType = "image/png"; image.sizeBytes = 48_213
        image.attachmentHash = UserDefaults.standard.string(forKey: "FONDATION_CONTEXT_IMAGE_HASH") ?? String(repeating: "0", count: 64)
        var unknown = ComposerContextRecord(kind: "notebook-cell")
        unknown.label = "Notebook cell"; unknown.payload = "{\"cell\":3}"
        return [term, review, thread, skill, mention, env, annotation, image, unknown].map { .init(contextId: $0.contextId, record: $0) }
            + [.init(contextId: "ctx_missing", record: nil)]
    }
}

struct MobileScreensContextAlert: Equatable {
    let title: String
    let message: String
}
