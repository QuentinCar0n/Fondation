import SwiftUI
import FondationKit

/// Ligne de variable d'environnement provider (T3) : NAME, « Sensitive, stored separately » / « Plain text », valeur, Remove.
struct ProviderEnvVarRow: View {
    let instanceId: String
    @Binding var name: String
    @Binding var value: String
    /// Secret lu depuis un fournisseur de secrets (Réglages > Secrets) au lieu d'une valeur.
    var secret: Binding<SecretRefW3?> = .constant(nil)
    /// Valeur rangée par le démon (trousseau) : jamais réaffichée, même cochée en clair.
    var stored = false
    var baseURL: URL? = nil
    let onSave: () -> Void
    let onRemove: () -> Void
    @AppStorage private var plainCSV: String

    @State private var draft = ""

    init(instanceId: String, name: Binding<String>, value: Binding<String>, secret: Binding<SecretRefW3?> = .constant(nil), stored: Bool = false, baseURL: URL? = nil, onSave: @escaping () -> Void, onRemove: @escaping () -> Void) {
        self.instanceId = instanceId
        _name = name
        _value = value
        self.secret = secret
        self.stored = stored
        self.baseURL = baseURL
        self.onSave = onSave
        self.onRemove = onRemove
        _plainCSV = AppStorage(wrappedValue: "", "pref.provider.plainVars.\(instanceId)")
    }

    private var plainNames: Set<String> { Set(plainCSV.split(separator: ",").map(String.init)) }
    private var isPlain: Bool { plainNames.contains(name) }
    private var displayName: String { name.isEmpty ? "value" : name }

    var body: some View {
        HStack(spacing: 8) {
            STextField(placeholder: "NAME", text: $name, width: 180, mono: true) { onSave() }
            // Case T3 dédiée : cochée, la valeur est un secret rangé à part ; décochée, du texte en clair.
            Toggle("Sensitive", isOn: Binding(get: { !isPlain }, set: { sensitive in
                var s = plainNames
                if sensitive { s.remove(name) } else { s.insert(name) }
                plainCSV = s.filter { !$0.isEmpty }.sorted().joined(separator: ",")
            }))
            .toggleStyle(.checkbox).font(SFont.ui(12))
            .accessibilityLabel("Mark environment variable \(displayName) as sensitive")
            .help(isPlain ? "Plain text" : "Sensitive, stored separately")
            ProviderSecretSource(secret: secret, label: name.isEmpty ? "Secret" : name, baseURL: baseURL) {
                value = ""
                onSave()
            }
            if secret.wrappedValue != nil {
                EmptyView()
            } else if isPlain && !stored {
                TextField("value", text: $value).textFieldStyle(.roundedBorder).onSubmit { onSave() }
                    .accessibilityLabel("\(name) value")
            } else {
                // T3 SecretInput : la valeur enregistrée n'est pas réaffichée, une saisie la remplace.
                SecureField(value.isEmpty ? "Not set" : "Stored secret, enter a new value to replace", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { guard !draft.isEmpty else { return }; value = draft; draft = ""; onSave() }
                    .accessibilityLabel("\(name) value")
            }
            Button(action: onRemove) { Image(systemName: "trash") }
                .buttonStyle(.plain).foregroundStyle(T3.removed)
                .accessibilityLabel("Remove \(name.isEmpty ? "variable" : name)")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}
