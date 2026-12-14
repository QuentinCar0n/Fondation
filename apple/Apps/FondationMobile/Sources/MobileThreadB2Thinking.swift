import SwiftUI
import FondationKit

/// [threads-B2] T3 ThreadThinkingRow (thread-work-log.tsx) : ligne vivante en fin de fil pendant un tour,
/// tant que la réponse ne s'écrit pas. Icône cerveau, libellé "Thinking", annoncé comme un seul élément.
struct MobileThreadB2ThinkingRow: View {
    let page: TimelinePage

    /// T3 threadFeed.ts : isWorking, pas de compactage en cours, dernière ligne pas une réponse en cours d'écriture.
    static func shows(_ page: TimelinePage) -> Bool {
        let rs = page.thread.runState
        guard rs.isWorking, rs.kind != "compacting" else { return false }
        if let last = page.items.last, last.kind.type == "assistant_message", last.kind.streaming == true { return false }
        return true
    }

    @State private var pulse = false

    var body: some View {
        if Self.shows(page) {
            HStack(spacing: 8) {
                Image(systemName: "brain")
                    .font(.system(size: 13))
                    .foregroundStyle(T3M.muted)
                    .frame(width: 18)
                Text("Thinking")
                    .font(.system(size: 14))
                    .foregroundStyle(T3M.muted)
            }
            .opacity(pulse ? 0.45 : 1)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
            .onAppear { pulse = true }
            .frame(minHeight: 32, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Thinking")
            .accessibilityIdentifier("b2-thinking-row")
        }
    }
}
