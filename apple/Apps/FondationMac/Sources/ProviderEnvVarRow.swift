import SwiftUI
import FondationKit

/// Ligne de variable d'environnement provider (T3) : NAME, « Sensitive, stored separately » / « Plain text », valeur, Remove.
struct ProviderEnvVarRow: View {
    let instanceId: String
    @Binding var name: String
    @Binding var value: String
    let onSave: () -> Void
    let onRemove: () -> Void
    @AppStorage private var plainCSV: String

    init(instanceId: String, name: Binding<String>, value: Binding<String>, onSave: @escaping () -> Void, onRemove: @escaping () -> Void) {
        self.instanceId = instanceId
        _name = name
        _value = value
        self.onSave = onSave
        self.onRemove = onRemove
        _plainCSV = AppStorage(wrappedValue: "", "pref.provider.plainVars.\(instanceId)")
    }

    private var plainNames: Set<String> { Set(plainCSV.split(separator: ",").map(String.init)) }
    private var isPlain: Bool { plainNames.contains(name) }

    var body: some View {
        HStack(spacing: 8) {
            STextField(placeholder: "NAME", text: $name, width: 180, mono: true) { onSave() }
            SPicker(value: Binding(get: { isPlain ? "plain" : "sensitive" }, set: { v in
                var s = plainNames
                if v == "plain" { s.insert(name) } else { s.remove(name) }
                plainCSV = s.filter { !$0.isEmpty }.sorted().joined(separator: ",")
            }), options: [("sensitive", "Sensitive, stored separately"), ("plain", "Plain text")], width: 200, label: "\(name.isEmpty ? "Variable" : name) storage")
            if isPlain {
                TextField("value", text: $value).textFieldStyle(.roundedBorder).onSubmit { onSave() }
                    .accessibilityLabel("\(name) value")
            } else {
                SecureField("value", text: $value).textFieldStyle(.roundedBorder).onSubmit { onSave() }
                    .accessibilityLabel("\(name) value")
            }
            Button(action: onRemove) { Image(systemName: "trash") }
                .buttonStyle(.plain).foregroundStyle(T3.removed)
                .accessibilityLabel("Remove \(name.isEmpty ? "variable" : name)")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}
