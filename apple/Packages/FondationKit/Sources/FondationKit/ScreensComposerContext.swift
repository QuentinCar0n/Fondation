import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// [ios-screens] T3 contracts ComposerContextRecord + mobile ComposerContextSheet / ComposerEditor :
// les éléments de contexte du brouillon (sortie de terminal, commentaire de revue, fil, skill, fichier,
// machine, élément ou annotation de page web, pièce jointe) sont des enregistrements typés. Dans le
// message envoyé, chacun part comme lien `[Context: <libellé>](fondation-context://v1/<id>?d=<json base64url>)` ;
// le démon remplace le lien par son texte pour le fournisseur (screens_extras.rs). Un type inconnu garde
// sa charge telle quelle ("Its payload will be preserved when sent."). Copier un message ou les puces du
// brouillon met ces liens dans le presse-papiers ; les coller dans un composer recrée les puces.

public struct ComposerContextRecord: Codable, Equatable, Identifiable, Sendable {
    public var contextId: String
    public var kind: String
    public var title: String?
    public var path: String?
    public var label: String?
    public var text: String?
    public var terminalLabel: String?
    public var lineStart: Int?
    public var lineEnd: Int?
    public var pageUrl: String?
    public var pageTitle: String?
    public var comment: String?
    public var targetSummary: String?
    public var styleChanges: [String]?
    public var elementName: String?
    public var selector: String?
    public var htmlPreview: String?
    public var styles: String?
    public var sourceLocation: String?
    public var name: String?
    public var skillDescription: String?
    public var mimeType: String?
    public var sizeBytes: Int?
    public var attachmentHash: String?
    public var environmentId: String?
    public var threadId: String?
    public var prNumber: Int?
    public var prTitle: String?
    public var prState: String?
    /// PR en brouillon (T3 pullRequest.isDraft) : l'état s'affiche « draft ».
    public var prIsDraft: Bool?
    public var prHead: String?
    public var prBase: String?
    public var prUrl: String?
    /// Charge d'un type que cette version ne connaît pas, renvoyée telle quelle.
    public var payload: String?
    /// Marqué au collage quand la source n'a pas pu fournir la référence.
    public var unavailable: Bool?
    /// Texte remis au fournisseur.
    public var prompt: String?

    public var id: String { contextId }

    public init(kind: String, contextId: String = "ctx_" + UUID().uuidString.prefix(12).lowercased()) {
        self.kind = kind
        self.contextId = contextId
    }

    public static let knownKinds: Set<String> = ["terminal", "review-comment", "thread", "skill", "mention", "environment",
                                                 "element", "preview-annotation", "image", "file"]

    /// "payload" in record : type non pris en charge par cette version.
    public var isUnsupported: Bool { !Self.knownKinds.contains(kind) }
    public var isAttachment: Bool { (kind == "image" || kind == "file") && attachmentHash != nil }

    /// Libellé de la puce (composerContextLabel).
    public var displayLabel: String {
        switch kind {
        case "terminal":
            let base = terminalLabel ?? "Terminal"
            if let a = lineStart, let b = lineEnd { return "\(base) \(a)–\(b)" }
            return base
        case "review-comment": return path.map { ($0 as NSString).lastPathComponent } ?? (prNumber.map { "#\($0)" } ?? "Review comment")
        case "thread": return title ?? "Thread"
        case "skill": return "$" + (name ?? "skill")
        case "mention": return path.map { ($0 as NSString).lastPathComponent } ?? "File"
        case "environment": return label ?? "Machine"
        case "element": return elementName ?? "Element"
        case "preview-annotation": return pageTitle ?? pageUrl ?? "Page comment"
        case "image", "file": return name ?? "Attachment"
        default: return label ?? kind
        }
    }

    /// Texte pour le fournisseur, calculé une fois à l'envoi.
    public var promptText: String {
        if let prompt, !prompt.isEmpty { return prompt }
        if isUnsupported { return payload ?? "" }
        var lines: [String] = []
        func add(_ k: String, _ v: String?) { if let v, !v.isEmpty { lines.append("\(k): \(v)") } }
        add("Kind", kind)
        add("Terminal", terminalLabel)
        if let a = lineStart, let b = lineEnd { lines.append("Lines: \(a)-\(b)") }
        add("Thread", title)
        add("Skill", kind == "skill" ? name : nil)
        add("Description", skillDescription)
        add("Path", path)
        add("Machine", label)
        add("Page", pageTitle)
        add("URL", pageUrl)
        add("Comment", comment)
        add("Selection", targetSummary)
        add("Requested changes", styleChanges?.joined(separator: "\n"))
        add("Element", elementName)
        add("Selector", selector)
        add("Source", sourceLocation)
        add("HTML", htmlPreview)
        add("Styles", styles)
        if kind == "image" || kind == "file" { add("File", name); add("Attachment", attachmentHash) }
        if let n = prNumber { lines.append("Pull request: #\(n) \(prTitle ?? "")") }
        if let text, !text.isEmpty { lines.append(text) }
        return lines.joined(separator: "\n")
    }

    // MARK: lien dans le message

    static let scheme = "fondation-context"
    static let hrefPrefix = "\(scheme)://v1/"

    private static func b64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func unb64url(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    /// Lien envoyé dans le message (le texte pour le fournisseur part dans la charge).
    public var serialized: String {
        var r = self
        r.prompt = promptText
        let json = (try? JSONEncoder().encode(r)) ?? Data()
        let safe = displayLabel.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
            .replacingOccurrences(of: "\n", with: " ")
        return "[Context: \(safe)](\(Self.hrefPrefix)\(contextId)?d=\(Self.b64url(json)))"
    }

    /// Référence trouvée dans un texte : l'id et l'enregistrement si la charge se lit.
    public struct Reference: Equatable, Sendable {
        public var contextId: String
        public var record: ComposerContextRecord?
        public init(contextId: String, record: ComposerContextRecord?) {
            self.contextId = contextId
            self.record = record
        }
    }

    /// collectComposerContextReferences : références du texte et texte sans les liens.
    public static func collect(_ text: String) -> (references: [Reference], rest: String) {
        guard text.contains("](\(hrefPrefix)") else { return ([], text) }
        var out: [Reference] = []
        var rest = ""
        var cursor = text.startIndex
        while let open = text.range(of: "[Context: ", range: cursor..<text.endIndex),
              let mid = text.range(of: "](\(hrefPrefix)", range: open.upperBound..<text.endIndex),
              let close = text.range(of: ")", range: mid.upperBound..<text.endIndex) {
            rest += text[cursor..<open.lowerBound]
            let href = String(text[mid.upperBound..<close.lowerBound])
            let parts = href.split(separator: "?", maxSplits: 1).map(String.init)
            let id = parts.first ?? ""
            var record: ComposerContextRecord?
            if parts.count == 2, parts[1].hasPrefix("d="), let data = unb64url(String(parts[1].dropFirst(2))) {
                record = try? JSONDecoder().decode(ComposerContextRecord.self, from: data)
            }
            out.append(Reference(contextId: id, record: record))
            cursor = close.upperBound
        }
        rest += text[cursor...]
        return (out, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public extension Notification.Name {
    /// object: ComposerContextRecord. Ajoute un élément de contexte au brouillon.
    static let fondationAddComposerContext = Notification.Name("fondation.addComposerContext")
    /// object: ComposerContextRecord.Reference. Ouvre la feuille d'un contexte envoyé.
    static let fondationOpenComposerContext = Notification.Name("fondation.openComposerContext")
}

/// Puce d'un contexte dans un message envoyé ou dans le brouillon.
public struct ComposerContextChip: View {
    let reference: ComposerContextRecord.Reference
    var onTap: (() -> Void)?
    /// [ios-parity2] T3 ThreadFeed : « Could not copy context » si le presse-papiers refuse l'écriture.
    @State private var copyFailed = false

    public init(reference: ComposerContextRecord.Reference, onTap: (() -> Void)? = nil) {
        self.reference = reference
        self.onTap = onTap
    }

    static func icon(_ kind: String?) -> String {
        switch kind {
        case "terminal": return "terminal"
        case "review-comment": return "text.bubble"
        case "thread": return "bubble.left.and.bubble.right"
        case "skill": return "sparkles"
        case "mention": return "doc.text"
        case "environment": return "desktopcomputer"
        case "element", "preview-annotation": return "cursorarrow.rays"
        case "image": return "photo"
        case "file": return "paperclip"
        default: return "questionmark.square.dashed"
        }
    }

    public var body: some View {
        let r = reference.record
        let unavailable = r == nil || r?.unavailable == true
        let label = r?.displayLabel ?? "Unavailable context"
        Button {
            if let onTap { onTap() } else { NotificationCenter.default.post(name: .fondationOpenComposerContext, object: reference) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: unavailable ? "exclamationmark.triangle" : Self.icon(r?.kind)).font(.system(size: 11, weight: .semibold))
                Text(label).font(.system(size: 12)).lineLimit(1)
            }
            .foregroundStyle(unavailable ? Color.orange : Color.secondary)
            .padding(.horizontal, 8).frame(height: 24)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(unavailable ? "\(label), unavailable" : label)
        .accessibilityHint("Opens context details")
        // [threads-B2] T3 ThreadFeed.tsx 3108-3141 : appui long titré par le libellé (« Context unavailable »
        // sans enregistrement), « Open context » et « Copy context » (le lien du contexte, grisé sans enregistrement).
        .contextMenu {
            Section(r?.label ?? r?.displayLabel ?? "Context unavailable") {
                Button {
                    if let onTap { onTap() } else { NotificationCenter.default.post(name: .fondationOpenComposerContext, object: reference) }
                } label: { Label("Open context", systemImage: "arrow.up.right.square") }
                Button {
                    guard let r else { return }
                    let simulateFailure = ProcessInfo.processInfo.environment["FONDATION_B2_TEST"]?.contains("copy-fail") == true
                    #if os(iOS)
                    if !simulateFailure { UIPasteboard.general.string = r.serialized }
                    if !simulateFailure && UIPasteboard.general.string == r.serialized {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    } else { copyFailed = true }
                    #else
                    NSPasteboard.general.clearContents()
                    if simulateFailure || !NSPasteboard.general.setString(r.serialized, forType: .string) { copyFailed = true }
                    #endif
                } label: { Label("Copy context", systemImage: "doc.on.doc") }
                .disabled(r == nil)
            }
        }
        .alert("Could not copy context", isPresented: $copyFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Try copying this context again.") }
    }
}

/// Puces de contexte d'un message envoyé, sur plusieurs lignes au besoin.
struct ComposerContextChipRow: View {
    let refs: [ComposerContextRecord.Reference]
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { ForEach(refs, id: \.contextId) { ComposerContextChip(reference: $0) } }
            VStack(alignment: .leading, spacing: 6) { ForEach(refs, id: \.contextId) { ComposerContextChip(reference: $0) } }
        }
    }
}
