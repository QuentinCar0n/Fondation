import FondationKit
import SwiftUI

// [threads-B2] T3 ThreadFeed.tsx 1547-1566 : un passage cité qui apparaît plusieurs fois dans la réponse ouvre
// la feuille « Choose quote source » ; section « This text appears more than once. Choose the passage you
// selected. », une ligne « Occurrence <i> of <n> » par passage, décrite par son contexte (préfixe, texte, suffixe).
// Le choix fixe la position de la citation envoyée (start, prefix, suffix).

struct MobileThreadB2QuoteChoice: Identifiable, Equatable {
    let index: Int
    let count: Int
    let start: Int
    let before: String
    let after: String
    var id: Int { start }
}

struct MobileThreadB2QuoteChoices: Identifiable, Equatable {
    let quote: String
    let choices: [MobileThreadB2QuoteChoice]
    var id: String { quote }
}

enum MobileThreadB2Quote {
    /// Toutes les positions (en caractères) du passage dans le message.
    static func starts(of quote: String, in message: String) -> [Int] {
        guard !quote.isEmpty else { return [] }
        var out: [Int] = []
        var from = message.startIndex
        while let r = message.range(of: quote, range: from..<message.endIndex) {
            out.append(message.distance(from: message.startIndex, to: r.lowerBound))
            from = message.index(after: r.lowerBound)
        }
        return out
    }

    /// Contexte T3 (80 caractères de chaque côté, coupés au mot) autour d'une position donnée.
    static func context(of quote: String, in message: String, start: Int) -> (before: String, after: String) {
        guard start >= 0, start + quote.count <= message.count else { return ("", "") }
        let lo = message.index(message.startIndex, offsetBy: start)
        let hi = message.index(lo, offsetBy: quote.count)
        let flat: (Substring) -> String = { $0.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression) }
        var before = flat(message[..<lo])
        var after = flat(message[hi...])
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

    /// nil quand le passage n'apparaît qu'une fois (citation directe, sans feuille).
    static func choices(for quote: String, in message: String?) -> MobileThreadB2QuoteChoices? {
        guard let message else { return nil }
        let all = starts(of: quote, in: message)
        guard all.count > 1 else { return nil }
        return MobileThreadB2QuoteChoices(quote: quote, choices: all.enumerated().map { i, s in
            let c = context(of: quote, in: message, start: s)
            return MobileThreadB2QuoteChoice(index: i, count: all.count, start: s, before: c.before, after: c.after)
        })
    }
}

struct MobileThreadB2QuoteSourceSheet: View {
    let choices: MobileThreadB2QuoteChoices
    let onPick: (MobileThreadB2QuoteChoice) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(choices.choices) { c in
                        Button {
                            onPick(c)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Occurrence \(c.index + 1) of \(c.count)").font(.system(size: 15)).foregroundStyle(T3M.fg)
                                Text(c.before + choices.quote + c.after).font(.system(size: 12)).foregroundStyle(T3M.muted)
                                    .lineLimit(3)
                            }
                        }
                    }
                } header: {
                    Text("This text appears more than once. Choose the passage you selected.")
                        .textCase(nil)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Choose quote source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}
