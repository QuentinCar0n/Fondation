import SwiftUI
import FondationKit

/// Aperçu de la police du prompt (T3 `Prompt font preview`) : phrase d'exemple avec une puce de skill
/// (« Skill frontend-design. Show details ») et deux puces de fichier (« Preview <chemin> »).
struct PromptFontPreview: View {
    @Environment(\.colorScheme) private var scheme
    let font: Font
    let monoSize: CGFloat
    @State private var showSkill = false

    private static let testPath = "apps/web/src/terminal/ghostty/surface.test.ts"
    private static let panelsPath = "apps/web/src/components/settings/SettingsPanels.tsx"

    var body: some View {
        ForgeFlowLayout(spacing: 0) {
            words("Use ")
            Button { showSkill.toggle() } label: { chip("frontend-design", icon: "sparkles", accent: true) }
                .buttonStyle(.plain)
                .accessibilityLabel("Skill frontend-design. Show details")
                .popover(isPresented: $showSkill, arrowEdge: .bottom) { skillDetails }
            words(" to fix the flaky test in ")
            Button {} label: { chip("surface.test.ts", icon: "file-text") }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \(Self.testPath)")
            words(" and align the header with ")
            Button {} label: { chip("SettingsPanels.tsx", icon: "file-text") }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \(Self.panelsPath)")
            words(" before shipping.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Prompt font preview")
    }

    @ViewBuilder private func words(_ s: String) -> some View {
        // Un Text par mot (espace final conservé) pour que la mise en page passe à la ligne comme du texte.
        let parts: [String] = Self.tokens(s)
        ForEach(Array(parts.enumerated()), id: \.offset) { _, w in
            Text(w).font(font).foregroundStyle(T3.text(scheme))
        }
    }

    private static func tokens(_ s: String) -> [String] {
        let raw = s.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        var out: [String] = []
        for (i, w) in raw.enumerated() { out.append(i == raw.count - 1 ? w : w + " ") }
        return out.filter { !$0.isEmpty }
    }

    private func chip(_ text: String, icon: String, accent: Bool = false) -> some View {
        HStack(spacing: 3) {
            LucideIcon(name: icon, size: 12)
            Text(text).font(accent ? font : .system(size: monoSize, design: .monospaced))
        }
        .foregroundStyle(accent ? T3SettingsView.accent : T3.text(scheme))
        .padding(.horizontal, 4)
        .frame(height: 20)
        .background(RoundedRectangle(cornerRadius: 4).fill(scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05)))
    }

    private var skillDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Skill").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            Text("frontend-design").font(SFont.ui(13, .semibold))
            Text("frontend-design").font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
            Text("No description is available for this skill.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        }
        .padding(12)
        .frame(width: 260, alignment: .leading)
    }
}

/// Bouton T3 « <résumé>. Show where this value comes from » : popover des couches (Environment, Default).
struct SProvenanceButton: View {
    @Environment(\.colorScheme) private var scheme
    let environment: String
    let value: String
    let builtIn: String
    var isSet = false
    @State private var open = false

    private var summary: String { isSet ? "Set on the environment" : "Built-in default" }

    var body: some View {
        Button { open.toggle() } label: {
            LucideIcon(name: "layers", size: 12).foregroundStyle(isSet ? T3SettingsView.accent : SettingsColors.muted(scheme))
                .frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(summary). Show where this value comes from")
        .help(summary)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(environment).font(SFont.ui(12, .semibold))
                layer("Environment", isSet ? value : "Inherits", winning: isSet)
                layer("Default", builtIn, winning: !isSet)
            }
            .padding(12)
            .frame(width: 240, alignment: .leading)
        }
    }

    private func layer(_ name: String, _ v: String, winning: Bool) -> some View {
        HStack {
            Text(name).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            Spacer()
            Text(v).font(SFont.ui(12, winning ? .semibold : .regular)).foregroundStyle(winning ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme))
        }
    }
}

/// Bouton T3 « <outil>: not installed. Show details » / « <outil>: version X. Show details » (page Devices).
struct DeviceToolInfoButton: View {
    @Environment(\.colorScheme) private var scheme
    let tool: String
    let state: String
    let version: String
    @State private var open = false

    private var installed: Bool { state == "Installed" }
    private var label: String {
        if !installed { return state == "checking" ? "\(tool): checking. Show details" : "\(tool): not installed. Show details" }
        return version.isEmpty ? "\(tool): version unknown. Show details" : "\(tool): version \(version). Show details"
    }

    var body: some View {
        Button { open.toggle() } label: {
            LucideIcon(name: "info", size: 12).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text(tool).font(SFont.ui(13, .semibold))
                Text(installed ? "Running" : "Not running").font(SFont.ui(12)).foregroundStyle(installed ? T3.added : SettingsColors.muted(scheme))
                HStack { Text("Installed").foregroundStyle(SettingsColors.muted(scheme)); Spacer(); Text(installed ? (version.isEmpty ? "Version unknown" : version) : "None") }
                    .font(SFont.ui(12))
            }
            .padding(12)
            .frame(width: 240, alignment: .leading)
        }
    }
}
