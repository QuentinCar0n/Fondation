import SwiftUI
import FondationKit

// Commentaires de ligne d'une revue (T3 desktop) : « Add to review » ouvre un brouillon sous la
// ligne (« Add a comment… »), le commentaire reste en attente (« Pending. Sent when you submit the
// review ») et part avec la revue dans `comments[]` (GitHubPullRequestApi.submitReview).

/// Commentaire de ligne en attente.
struct PrPendingLineComment: Identifiable, Equatable {
    var id = UUID()
    /// `chemin:ligne`, comme le menu de ligne.
    var ref: String
    var path: String
    var line: UInt32
    /// `RIGHT` (ajout ou contexte) | `LEFT` (ligne supprimée).
    var side: String
    var body: String
}

/// Brouillon sous une ligne : « Add a comment… », Cancel, « Add to review ».
struct PrLineDraftEditor: View {
    @Environment(\.colorScheme) private var scheme
    let ref: String
    let onCancel: () -> Void
    let onAdd: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ref).font(.system(size: 11, design: .monospaced)).foregroundStyle(AU.muted(scheme))
            TextEditor(text: $text)
                .font(.system(size: 12.5))
                .focused($focused)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: 60, maxHeight: 140)
                .background(T3.composerBg(scheme))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(T3.composerBorder(scheme), lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Add a comment…").font(.system(size: 12.5)).foregroundStyle(T3.textDim(scheme))
                            .padding(.horizontal, 11).padding(.vertical, 6).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Line comment")
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Add to review") { onAdd(trimmed) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .fAccentProminentButton(glass: false)
                    .disabled(trimmed.isEmpty)
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(AU.hairline(scheme).opacity(0.25))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10).padding(.vertical, 4)
        .onAppear { focused = true }
    }
}

/// Action par défaut d'une ligne du diff (AXPress, VoiceOver) et clic sur la ligne : ouvre le
/// brouillon de commentaire, comme le clic sur une ligne dans T3 desktop.
struct PrLineReviewAction: ViewModifier {
    let file: String
    let line: DiffLine
    let onAddToReview: ((String, DiffLine) -> Void)?

    func body(content: Content) -> some View {
        if let onAddToReview {
            let ref = "\(file):\(line.newLine ?? line.oldLine ?? 0)"
            content
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Add to review")
                .accessibilityAction { onAddToReview(ref, line) }
        } else {
            content
        }
    }
}
