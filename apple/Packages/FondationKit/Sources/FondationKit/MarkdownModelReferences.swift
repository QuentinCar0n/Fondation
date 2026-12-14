import Foundation
import Observation

/// [threads-A] Références de modèle dans le texte (T3 `collectComposerModelMentions`,
/// `enrichedModelReference`, EnrichedMarkdownText.tsx) : un jeton `model:<instance>/<modèle>`
/// devient un lien. L'appui ouvre une alerte (libellé, puis fournisseur et source) ; l'appui long
/// propose « Copy model reference » et « Share model reference ».
/// Version des libellés de modèle : lue pendant le rendu, elle redessine les mentions quand
/// la liste des fournisseurs arrive après le premier affichage du message.
@Observable @MainActor public final class MarkdownModelLabels {
    public static let shared = MarkdownModelLabels()
    public var version = 0
}

public enum MarkdownModelReferences {
    /// Fournisseurs connus du démon (mis à jour par `refreshProviders`), pour les libellés.
    nonisolated(unsafe) public static var providers: [ProviderInstanceStatus] = []

    /// Schéma interne des liens de référence de modèle.
    public static let scheme = "fondation-model"

    public struct Reference: Equatable, Sendable {
        public let source: String
        public let instanceId: String
        public let model: String
        public let label: String
        public let providerLabel: String
    }

    /// Jetons `model:<instance>/<modèle>` d'un texte, avec leur plage.
    public static func mentions(in text: String) -> [(range: NSRange, source: String)] {
        guard text.contains("model:"),
              let re = try? NSRegularExpression(pattern: #"(?<![\w/])model:([A-Za-z0-9._-]+)/([A-Za-z0-9._:-]*[A-Za-z0-9_])"#) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ($0.range, ns.substring(with: $0.range)) }
    }

    public static func resolve(_ source: String) -> Reference? {
        guard source.hasPrefix("model:") else { return nil }
        let body = source.dropFirst("model:".count)
        guard let slash = body.firstIndex(of: "/") else { return nil }
        let instance = String(body[..<slash]), model = String(body[body.index(after: slash)...])
        guard !instance.isEmpty, !model.isEmpty else { return nil }
        let provider = providers.first { $0.instanceId == instance }
        let label = provider?.models.first { $0.id == model }?.label ?? model
        let providerLabel = provider?.label ?? instance
        return Reference(source: source, instanceId: instance, model: model, label: label, providerLabel: providerLabel)
    }

    /// Lien interne d'une référence ; `source(of:)` le relit.
    public static func url(for source: String) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "ref"
        c.queryItems = [URLQueryItem(name: "s", value: source)]
        return c.url
    }

    public static func source(of url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "s" }?.value
    }

    /// T3 `enrichedModelDetails` : « <fournisseur>\n<source> ».
    public static func details(_ r: Reference) -> String { "\(r.providerLabel)\n\(r.source)" }
}
