import Foundation

// Réglage « Title generation model » : le démon demande un titre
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

    /// What an answer of the daemon says: no value yet (404) is the default, a failure is `nil`.
    static func read(code: Int, data: Data) -> TitleGenerationSetting? {
        if code == 404 { return TitleGenerationSetting() }
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(TitleGenerationSetting.self, from: data)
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
    /// The setting read from the daemon, `nil` when the read failed: the page then keeps its
    /// controls off, so a default is never saved over what the person chose.
    public func loadTitleGenerationSetting() async -> TitleGenerationSetting? {
        let (code, data) = await fetchKVStatus(TitleGenerationSetting.kvKey)
        return TitleGenerationSetting.read(code: code, data: data)
    }

    /// Reads the setting again until the daemon answers. `nil` only when the task is cancelled.
    public func waitForTitleGenerationSetting() async -> TitleGenerationSetting? {
        while !Task.isCancelled {
            if let s = await loadTitleGenerationSetting() { return s }
            try? await Task.sleep(for: .seconds(3))
        }
        return nil
    }

    /// Changes one part of the setting on top of what the daemon has now, so the parts another
    /// device wrote stay. The setting as saved, `nil` when nothing was saved.
    public func changeTitleGenerationSetting(_ change: (inout TitleGenerationSetting) -> Void) async -> TitleGenerationSetting? {
        guard var s = await loadTitleGenerationSetting() else { return nil }
        change(&s)
        return await saveTitleGenerationSetting(s) ? s : nil
    }

    @discardableResult
    public func saveTitleGenerationSetting(_ s: TitleGenerationSetting) async -> Bool {
        guard let data = try? JSONEncoder().encode(s) else { return false }
        return await putKV(TitleGenerationSetting.kvKey, json: data)
    }
}
