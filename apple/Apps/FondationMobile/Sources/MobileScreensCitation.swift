import FondationKit
import SwiftUI
import UIKit

// [ios-screens] T3 iOS AssistantCitationSheet.tsx : feuille "Quote" d'une citation du brouillon.
// Passage cité avec son contexte, section "Comment" (champ "Comment on quote", indice
// "Add an optional comment…", 8 000 caractères au plus ; "This comment makes the message too long to send.
// Shorten it to save and close." quand le message dépasserait 120 000 caractères), puis
// "Go to message", "Copy quote" et "Remove from draft". La puce de citation du composer l'ouvre.

/// Citation du brouillon : texte cité, message d'origine, commentaire facultatif.
struct MobileScreensCitation: Equatable {
    var text: String
    var messageId: String?
    var comment = ""

    static let maxComment = 8_000
    static let maxInput = 120_000

    /// Bloc envoyé au fournisseur : la citation en `>` puis le commentaire.
    func serialized() -> String {
        var out = "> " + text.replacingOccurrences(of: "\n", with: "\n> ")
        let c = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { out += "\n\n" + c }
        return out
    }
}

struct MobileScreensQuoteSheet: View {
    let citation: MobileScreensCitation
    /// Texte du brouillon hors citation, pour la limite d'envoi.
    let draft: String
    let context: (before: String, after: String)
    let onCommentChange: (String) -> Void
    let onGoToMessage: () -> Void
    /// nil : citation déjà envoyée (lien « Assistant quote » d'un message), lecture seule.
    var onRemove: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var comment = ""
    @State private var copied = false

    private var changed: Bool { comment.trimmingCharacters(in: .whitespacesAndNewlines) != citation.comment }
    private var tooLong: Bool {
        guard changed else { return false }
        var c = citation; c.comment = comment
        return c.serialized().count + 2 + draft.count > MobileScreensCitation.maxInput
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .top, spacing: 12) {
                        Capsule().fill(T3M.primary).frame(width: 4)
                        (Text(context.before).foregroundColor(T3M.muted)
                         + Text(citation.text).fontWeight(.medium).foregroundColor(T3M.fg)
                         + Text(context.after).foregroundColor(T3M.muted))
                            .font(.system(size: 16))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(16)
                    .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    if onRemove != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("COMMENT").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.muted).padding(.leading, 16)
                        VStack(alignment: .leading, spacing: 0) {
                            // Titre = libellé d'accessibilité (un TextField vertical ignore .accessibilityLabel).
                            TextField("Comment on quote", text: $comment, prompt: Text("Add an optional comment…"), axis: .vertical)
                                .lineLimit(4...12)
                                .accessibilityLabel("Comment on quote")
                                .font(.system(size: 16))
                                .foregroundStyle(T3M.fg)
                                .padding(.horizontal, 16).padding(.vertical, 12)
                                .frame(minHeight: 96, alignment: .topLeading)
                                .accessibilityLabel("Comment on quote")
                                .onChange(of: comment) { _, v in
                                    if v.count > MobileScreensCitation.maxComment { comment = String(v.prefix(MobileScreensCitation.maxComment)) }
                                }
                            if tooLong {
                                Text("This comment makes the message too long to send. Shorten it to save and close.")
                                    .font(.system(size: 15)).foregroundStyle(T3M.muted)
                                    .padding(.horizontal, 16).padding(.bottom, 12)
                            }
                        }
                        .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    } else if !citation.comment.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("COMMENT").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.muted).padding(.leading, 16)
                            Text(citation.comment).font(.system(size: 16)).foregroundStyle(T3M.fg).textSelection(.enabled)
                                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                                .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }

                    VStack(spacing: 0) {
                        action("arrow.up.right", "Go to message") {
                            guard !tooLong else { return }
                            close(); onGoToMessage()
                        }
                        Divider().padding(.leading, 52)
                        action("doc.on.doc", copied ? "Copied" : "Copy quote") {
                            UIPasteboard.general.string = citation.text
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            copied = true
                        }
                        .accessibilityLabel("Copy quote")
                        if let onRemove {
                            Divider().padding(.leading, 52)
                            action("trash", "Remove from draft", danger: true) { dismiss(); onRemove() }
                        }
                    }
                    .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 20)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle("Quote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { close() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close Quote")
                        .disabled(tooLong)
                }
            }
        }
        .interactiveDismissDisabled(tooLong)
        .onAppear { comment = citation.comment }
        .onDisappear { if changed && !tooLong { onCommentChange(comment.trimmingCharacters(in: .whitespacesAndNewlines)) } }
    }

    private func close() {
        if tooLong { return }
        dismiss()
    }

    private func action(_ icon: String, _ label: String, danger: Bool = false, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 16)).frame(width: 22)
                Text(label).font(.system(size: 16))
                Spacer()
            }
            .foregroundStyle(danger ? T3M.danger : T3M.fg)
            .padding(.horizontal, 16).frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// contextBefore / contextAfter de T3 (80 caractères autour du passage, coupés au mot).
    static func context(of quote: String, in message: String?) -> (before: String, after: String) {
        guard let message, let r = message.range(of: quote) else { return ("", "") }
        let flat: (Substring) -> String = { $0.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression) }
        var before = flat(message[..<r.lowerBound])
        var after = flat(message[r.upperBound...])
        if before.count > 80 {
            let cut = String(before.suffix(80))
            before = "…" + (cut.firstIndex(of: " ").map { String(cut[cut.index(after: $0)...]) } ?? cut)
        } else { before = String(before.drop(while: \.isWhitespace)) }
        if after.count > 80 {
            let cut = String(after.prefix(80))
            after = (cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? cut) + "…"
        } else {
            while after.last?.isWhitespace == true { after.removeLast() }
        }
        return (before, after)
    }
}

/// Citation envoyée ouverte depuis la puce d'un message (feuille en lecture seule).
struct MobileScreensSentCitation: Identifiable {
    let id = UUID()
    let citation: AssistantCitation
}
