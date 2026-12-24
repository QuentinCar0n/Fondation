import SwiftUI
import AppKit
import FondationKit

/// Éditeur de thème (ThemeEditorPanel) : Theme name, Appearance, Colors (Two colors, rest derived),
/// Advanced (Use advanced theme colors, Filter colors), CSS (Custom CSS, Clear CSS), Inspect.
/// Create theme / Edit theme, ⌘⌥⇧T depuis Appearance.
struct ThemeEditorSheet: View {
    @Environment(\.colorScheme) private var scheme
    /// nil = création, sinon le thème modifié.
    let editing: CustomTheme?
    let existingNames: [String]
    let onSave: (CustomTheme, _ replacing: String?) -> Void
    let onClose: () -> Void

    @State private var name = ""
    @State private var appearance = "dark"
    @State private var accent = Color(FStyle.hex(0x5D63E6))
    @State private var background = Color(FStyle.hex(0x161616))
    @State private var advanced = false
    @State private var foreground = Color(FStyle.hex(0xEDEDED))
    @State private var border = Color(FStyle.hex(0x2A2A2A))
    @State private var colorFilter = ""
    @State private var css = ""
    @State private var minimized = false
    @State private var infoNotes = PageInfoNotes()
    @State private var inspecting = false
    @State private var picked: String?
    @State private var error: String?

    private var advancedColors: [(String, Binding<Color>)] {
        [("Foreground", $foreground), ("Border", $border)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if !minimized {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        section("Theme name") {
                            STextField(placeholder: "e.g. Rosewood", text: $name, width: nil)
                                .accessibilityLabel("Theme name")
                        }
                        section("Appearance") {
                            Picker("Theme appearance", selection: $appearance) {
                                Text("Light").tag("light")
                                Text("Dark").tag("dark")
                            }
                            .pickerStyle(.segmented).labelsHidden().frame(width: 180)
                            .accessibilityLabel("Theme appearance")
                        }
                        section("Colors", detail: "Two colors, rest derived") {
                            colorRow("Accent", $accent)
                            colorRow("Background", $background)
                        }
                        section("Advanced") {
                            Toggle("Use advanced theme colors", isOn: $advanced)
                                .toggleStyle(.switch).controlSize(.small).settingsFont(13)
                            if advanced {
                                STextField(placeholder: "Filter colors", text: $colorFilter, width: nil)
                                    .accessibilityLabel("Filter colors")
                                let rows = advancedColors.filter { colorFilter.isEmpty || $0.0.localizedCaseInsensitiveContains(colorFilter) }
                                if rows.isEmpty {
                                    Text("No matches.").settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                                }
                                ForEach(rows, id: \.0) { colorRow($0.0, $0.1) }
                            }
                        }
                        section("CSS") {
                            HStack {
                                Text("Custom CSS").settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
                                Spacer()
                                SButton("Clear CSS") { css = "" }.disabled(css.isEmpty)
                            }
                            TextEditor(text: $css)
                                .textFont(12, design: .monospaced)
                                .scrollContentBackground(.hidden)
                                .frame(height: 110)
                                .padding(6)
                                .sField()
                                .accessibilityLabel("Custom CSS")
                                .accessibilityHint("Tab moves to the next control.")
                            SNote("Custom CSS", "Saved with this theme and included when you export it. Web and desktop only. Rules that load remote files are ignored.")
                        }
                    }
                }
                .frame(maxHeight: 520)
                if let error {
                    Text(error).settingsFont(12).foregroundStyle(FStyle.hex(0xF87171))
                }
                HStack {
                    SButton(inspecting ? "Cancel inspecting app colors" : "Inspect") { inspect() }
                        .accessibilityLabel(inspecting ? "Cancel inspecting app colors" : "Inspect app colors")
                        .help("Pick a color from the app")
                    if let picked {
                        Text(picked).textFont(12, design: .monospaced).foregroundStyle(SettingsColors.muted(scheme))
                    } else if inspecting {
                        Text("Select an element · Esc to cancel").settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    Spacer()
                    SButton("Cancel") { onClose() }
                    SButton(editing == nil ? "Create theme" : "Save changes", prominent: true) { save() }
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .pageInfoHost(infoNotes)
        .onAppear(perform: load)
    }

    private var header: some View {
        HStack {
            Text(editing == nil ? "Create theme" : "Edit theme").textFont(16, weight: .semibold)
            Spacer()
            PageInfoNotesButton(pageTitle: "Theme editor", notes: infoNotes)
            iconButton(minimized ? "chevron-up" : "chevron-down", minimized ? "Expand the theme editor" : "Minimize the theme editor") { minimized.toggle() }
            iconButton("x", "Close the theme editor", onClose)
        }
    }

    private func iconButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LucideIcon(name: icon, size: 14).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }

    private func section<C: View>(_ title: String, detail: String? = nil, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).settingsFont(12, .medium).foregroundStyle(SettingsColors.muted(scheme))
                if let detail { Text(detail).settingsFont(12).foregroundStyle(SettingsColors.muted(scheme).opacity(0.8)) }
            }
            content()
        }
    }

    private func colorRow(_ label: String, _ c: Binding<Color>) -> some View {
        HStack {
            Text(label).settingsFont(13).foregroundStyle(SettingsColors.strong(scheme))
            Spacer()
            Text(String(format: "#%06X", Self.hex(c.wrappedValue))).textFont(12, design: .monospaced)
                .foregroundStyle(SettingsColors.muted(scheme))
                .accessibilityLabel("\(label) picker hex value")
            ColorPicker(label, selection: c, supportsOpacity: false).labelsHidden()
                .accessibilityLabel(label)
        }
    }

    /// « Inspect app colors » : échantillonneur natif (NSColorSampler), équivalent de la pipette.
    private func inspect() {
        guard !inspecting else { inspecting = false; return }
        inspecting = true
        NSColorSampler().show { color in
            inspecting = false
            guard let color else { return }
            let hex = Self.hex(Color(nsColor: color))
            picked = String(format: "#%06X", hex)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(picked ?? "", forType: .string)
        }
    }

    private func load() {
        guard let t = editing else { return }
        name = t.name
        appearance = t.appearance ?? "dark"
        accent = Color(FStyle.hex(t.accent))
        if let b = t.background { background = Color(FStyle.hex(b)) }
        if let f = t.foreground { foreground = Color(FStyle.hex(f)) }
        if let b = t.border { border = Color(FStyle.hex(b)) }
        advanced = t.foreground != nil || t.border != nil
        css = t.customCSS ?? ""
    }

    private func save() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { error = "Name your theme first."; return }
        if n != editing?.name, existingNames.contains(n) { error = editing == nil ? "Could not create the theme." : "Could not save the theme."; return }
        let t = CustomTheme(name: n, accent: Self.hex(accent), appearance: appearance, background: Self.hex(background),
                            foreground: advanced ? Self.hex(foreground) : nil, border: advanced ? Self.hex(border) : nil,
                            customCSS: css.isEmpty ? nil : css)
        onSave(t, editing?.name)
        onClose()
    }

    static func hex(_ c: Color) -> UInt32 {
        let ns = NSColor(c).usingColorSpace(.sRGB) ?? .black
        return (UInt32((ns.redComponent * 255).rounded()) << 16) | (UInt32((ns.greenComponent * 255).rounded()) << 8) | UInt32((ns.blueComponent * 255).rounded())
    }
}
