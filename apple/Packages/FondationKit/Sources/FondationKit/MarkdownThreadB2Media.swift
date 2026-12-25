#if os(iOS)
import SwiftUI

// [threads-B2] Document ou fichier cité dans une réponse (pdf, docx, zip…) : lien texte au nom du fichier,
// libellé d'accessibilité « Open <nom> » (« Open file » sans nom), qui ouvre le fichier. Les sons et les
// vidéos ont la carte des médias (MediaCard.swift).

/// Lien texte d'un document.
struct MarkdownFileMediaLink: View {
    let url: URL
    let alt: String
    @Environment(\.openURL) private var openURL

    static func opens(_ url: URL) -> Bool {
        ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "zip", "gz", "tar",
         "txt", "rtf", "csv", "json", "md", "log", "html", "xml", "yaml", "yml"].contains(url.pathExtension.lowercased())
    }

    private var name: String {
        let n = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return n.isEmpty || n == "/" ? (alt.isEmpty ? "Open file" : alt) : n
    }

    var body: some View {
        Button { openURL(url) } label: {
            Text(name).textFont(15).foregroundStyle(FondationPalette.workingBlue)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isLink)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityLabel("Open \(name)")
    }
}
#endif
