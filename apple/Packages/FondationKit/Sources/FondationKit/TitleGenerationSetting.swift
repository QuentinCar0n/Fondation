import Foundation

// Réglage « Title generation model » (T3 `textGenerationModelSelection`) : le démon demande un titre
// court au CLI déjà connecté (crates/fondation-remote/src/thread_titles.rs), après le premier message
// d'un fil et pour « Regenerate title ». Stocké dans le KV du démon, clé `text_generation_model` :
// `{ "off": true }` ou `{ "instance_id": "...", "model": "..." }` ; vide = fournisseur du fil.

public struct TitleGenerationSetting: Codable, Sendable, Equatable {
    public var off: Bool
    public var instanceId: String?
    public var model: String?
    /// « Thread title instructions », ajoutées au prompt.
    public var instructions: String

    public static let kvKey = "text_generation_model"

    public init(off: Bool = false, instanceId: String? = nil, model: String? = nil, instructions: String = "") {
        self.off = off
        self.instanceId = instanceId
        self.model = model
        self.instructions = instructions
    }

    enum CodingKeys: String, CodingKey {
        case off, model, instructions
        case instanceId = "instance_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        off = try c.decodeIfPresent(Bool.self, forKey: .off) ?? false
        instanceId = try c.decodeIfPresent(String.self, forKey: .instanceId)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        instructions = try c.decodeIfPresent(String.self, forKey: .instructions) ?? ""
    }

    /// Valeur du sélecteur : "" (fournisseur du fil), "off", ou "instance/model".
    public var selection: String {
        if off { return "off" }
        guard let i = instanceId, !i.isEmpty else { return "" }
        if let m = model, !m.isEmpty { return "\(i)/\(m)" }
        return i
    }

    public mutating func setSelection(_ value: String) {
        off = value == "off"
        if off || value.isEmpty {
            instanceId = nil
            model = nil
            return
        }
        let parts = value.split(separator: "/", maxSplits: 1).map(String.init)
        instanceId = parts.first
        model = parts.count == 2 && !parts[1].isEmpty ? parts[1] : nil
    }
}

extension FondationStoreViewModel {
    /// Réglage lu sur le démon ; absent = valeurs par défaut (fournisseur du fil).
    public func loadTitleGenerationSetting() async -> TitleGenerationSetting {
        guard let data = await fetchKV(TitleGenerationSetting.kvKey),
              let s = try? JSONDecoder().decode(TitleGenerationSetting.self, from: data) else { return TitleGenerationSetting() }
        return s
    }

    @discardableResult
    public func saveTitleGenerationSetting(_ s: TitleGenerationSetting) async -> Bool {
        guard let data = try? JSONEncoder().encode(s) else { return false }
        return await putKV(TitleGenerationSetting.kvKey, json: data)
    }
}
