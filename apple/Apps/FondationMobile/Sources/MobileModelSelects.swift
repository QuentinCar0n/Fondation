import FondationKit
import SwiftUI

// [wave19] T3 ThreadSettingsSheet.tsx (section Options) : un descripteur `select` du modèle donne une ligne
// « <libellé> » avec sa valeur ; elle ouvre l'écran de choix titré par le libellé du descripteur, ou
// « Option » quand il n'en a pas (onOpenSubmenu). Le choix part avec le tour (`model_options.selects`).

enum MobileWave19ModelSelects {
    static let storageKey = "fondation.mobile.modelSelects"

    static func stored() -> [String: String] {
        guard let raw = UserDefaults.standard.string(forKey: storageKey), let d = raw.data(using: .utf8),
              let o = try? JSONDecoder().decode([String: String].self, from: d) else { return [:] }
        return o
    }

    static func save(_ id: String, _ value: String) {
        var o = stored()
        o[id] = value
        if let d = try? JSONEncoder().encode(o) { UserDefaults.standard.set(String(data: d, encoding: .utf8), forKey: storageKey) }
    }

    /// Choix courant d'un descripteur : la valeur enregistrée si elle est encore proposée, sinon le défaut.
    static func value(_ d: ModelSelectDescriptor, in stored: [String: String]) -> String? {
        if let v = stored[d.id], d.choices.contains(where: { $0.id == v }) { return v }
        return d.defaultChoice
    }

    /// Valeurs envoyées avec le tour, nil sans descripteur.
    static func values(for descriptors: [ModelSelectDescriptor]) -> [String: String]? {
        guard !descriptors.isEmpty else { return nil }
        let s = stored()
        var out: [String: String] = [:]
        for d in descriptors { if let v = value(d, in: s) { out[d.id] = v } }
        return out.isEmpty ? nil : out
    }

    static func title(_ d: ModelSelectDescriptor) -> String {
        let l = d.label?.trimmingCharacters(in: .whitespaces) ?? ""
        return l.isEmpty ? "Option" : l
    }
}

struct MobileWave19ModelSelectRows: View {
    let descriptors: [ModelSelectDescriptor]
    @AppStorage(MobileWave19ModelSelects.storageKey) private var raw = ""

    var body: some View {
        let stored = MobileWave19ModelSelects.stored()
        let _ = raw // relit l'écran quand un choix est enregistré
        ForEach(descriptors) { d in
            let current = MobileWave19ModelSelects.value(d, in: stored) ?? ""
            NavigationLink {
                MobileSettingsChoiceList(title: MobileWave19ModelSelects.title(d),
                                         options: d.choices.map { ($0.id, $0.label) },
                                         selection: Binding(get: { current }, set: { MobileWave19ModelSelects.save(d.id, $0) }))
            } label: {
                LabeledContent(MobileWave19ModelSelects.title(d), value: d.choices.first { $0.id == current }?.label ?? "")
            }
        }
    }
}
