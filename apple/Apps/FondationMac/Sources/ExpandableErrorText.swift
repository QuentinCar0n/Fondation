import FondationKit
import SwiftUI

/// `ExpandableText` (settings et `ThreadErrorBanner`) : texte replié sur 3 lignes avec « Show full error »
/// quand il est long (> 180 caractères), sur plusieurs lignes, ou quand la version courte diffère du texte
/// complet ; « Show less » le replie.
/// Simple mode (PLAN 6, lot 6): the shared `FInlineError`, one line with the full text on demand.
/// Advanced mode keeps the body below.
struct ExpandableErrorText: View {
    @Environment(\.colorScheme) private var scheme
    @UIModeSetting private var uiMode
    let text: String
    var collapsedText: String? = nil
    var expandLabel: String? = nil
    var font: Font = .system(size: 12)
    @State private var expanded = false

    var body: some View {
        let short = collapsedText ?? text
        let canExpand = ThreadErrorMessage.canExpand(text: text, collapsed: short)
        if uiMode == .simple {
            FInlineError(short, detail: canExpand ? text : nil)
                .font(font)
                .textSelection(.enabled)
        } else {
            standardBody(short: short, canExpand: canExpand)
        }
    }

    private func standardBody(short: String, canExpand: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(expanded ? text : short)
                .font(font).foregroundStyle(FStyle.fgMuted(scheme))
                .lineLimit(!expanded && canExpand ? 3 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if canExpand {
                Button(expanded ? "Show less" : (expandLabel ?? "Show full error")) { expanded.toggle() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FStyle.fgMuted(scheme))
                    .underline(false)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            }
        }
    }
}
