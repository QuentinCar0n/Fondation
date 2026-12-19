import SwiftUI
import FondationKit

/// Feuille « Customize » de T3 (SidebarRowLayout, `xs` / `Ws` / `Fs`) : aperçu One / Multiple environments,
/// Randomize, Preview width, lignes Top / Middle / Bottom / Hidden avec jetons déplaçables (glisser ou menu),
/// formes « Show <item> as » (Icon only / Icon and name, One line / Wrap to two lines), espaceur,
/// Row height (Fit each thread / Same height), Reset / Done. La sidebar applique la mise en page (SidebarCardLines).
struct SidebarRowLayoutSheet: View {
    @Environment(\.colorScheme) private var scheme
    let onDone: () -> Void

    @AppStorage(SidebarRowLayout.key) private var layoutJSON = ""
    @State private var layout = SidebarRowLayout.standard
    @State private var multiEnv = false
    @State private var sample = 0
    @State private var previewWidth: Double = 256

    private static let samples: [(title: String, project: String, branch: String, pr: String?, issues: Int, subagents: Int, status: String)] = [
        ("Fix the flaky deploy check", "fondation", "fix/login-flake", "#18630", 1, 0, "35m"),
        ("Review the onboarding copy", "website", "feat/search", nil, 0, 2, "Working"),
        ("Rename the settings sections", "fondation", "voice-models", "#18660", 3, 0, "Needs you"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Sidebar thread rows").font(.system(size: 16, weight: .semibold))
                Text("Choose what each thread row shows, and where.").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
            }
            HStack {
                Text("Preview").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                Spacer()
                Picker("Preview", selection: $multiEnv) {
                    Text("One environment").tag(false)
                    Text("Multiple environments").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 280)
                SButton("Randomize") { sample = (sample + 1) % Self.samples.count }
            }
            preview
            HStack {
                Text("Layout · drag items to move them").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                Spacer()
                spacerSource
            }
            ForEach(SidebarRowLayout.lines, id: \.self) { lineRow($0) }
            Text("A thread’s status, such as Working or Done, shows in place of its time. With the time hidden, the status stays at the end of the top line.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
            rowHeight
            HStack {
                SButton("Reset") { layout = .standard }
                    .disabled(layout == .standard)
                Spacer()
                SButton("Done", prominent: true) { layoutJSON = layout.json; onDone() }
            }
        }
        .padding(20)
        .frame(width: 680)
        .onAppear { layout = SidebarRowLayout.decode(layoutJSON) }
    }

    // ── Aperçu ──

    private var preview: some View {
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(0..<Self.samples.count, id: \.self) { i in previewCard((sample + i) % Self.samples.count, selected: i == 0) }
            }
            .padding(6)
            .frame(width: previewWidth, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Preview")
            HStack(spacing: 8) {
                Text("Preview width").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                Slider(value: $previewWidth, in: 208...560).frame(width: 200).accessibilityLabel("Preview width")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sField()
    }

    private func previewCard(_ index: Int, selected: Bool) -> some View {
        let s = Self.samples[index]
        let content = SidebarCardContent(
            projectIcon: AnyView(ProjectBadge(name: s.project, size: 14)),
            projectName: s.project,
            title: { wrap in AnyView(Text(s.title).font(.system(size: 13, weight: .medium)).foregroundStyle(T3.textStrong(scheme)).lineLimit(wrap ? 2 : 1)) },
            // Like the sidebar: the machine shows only with several machines.
            environment: multiEnv ? "Studio Mac" : nil,
            branch: s.branch, terminals: 0, pullRequest: s.pr, issues: s.issues,
            agent: AnyView(AgentLogo(id: "claude", label: "Claude", size: 12)),
            subagents: s.subagents,
            time: AnyView(Text(s.status).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))))
        return SidebarCardLines(layout: layout, content: content)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? T3.selectedRow(scheme) : .clear))
    }

    // ── Lignes ──

    private func keys(_ line: String) -> [(key: String, token: String)] {
        var spacers = 0
        return layout[line: line].map { t in
            let id = SidebarRowLayout.id(t)
            if id == "spacer" { defer { spacers += 1 }; return ("spacer-\(line)-\(spacers)", t) }
            return (id, t)
        }
    }

    private func lineRow(_ line: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(SidebarRowLayout.lineNames[line] ?? line).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 56, alignment: .leading)
            ForgeFlowLayout(spacing: 6) {
                if line == "hidden" && layout.hidden.isEmpty {
                    Text("Drop an item here to hide it.").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                }
                ForEach(keys(line), id: \.key) { item in chip(item.key, token: item.token, line: line) }
            }
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .padding(4)
            .sField()
            .dropDestination(for: String.self) { dropped, _ in
                for d in dropped {
                    let name = SidebarRowLayout.label(SidebarRowLayout.id(d))
                    // Lâché sur sa propre ligne : rien ne bouge (T3 « Put X back. »).
                    let same = keys(line).contains { $0.key == d }
                    layout.move(d, to: line)
                    if same { AccessibilityNotification.Announcement("Put \(name) back.").post() }
                }
                return true
            }
        }
    }

    /// Source « Spacer » : ajoute un espace flexible à une ligne (T3 : élément « Spacer » à glisser).
    private var spacerSource: some View {
        Menu {
            ForEach(["top", "middle", "bottom"], id: \.self) { l in
                Button("Add to \(SidebarRowLayout.lineNames[l] ?? l)") { layout.move("spacer-new", to: l) }
            }
        } label: {
            HStack(spacing: 4) { Image(systemName: "plus").font(.system(size: 10)); Text("Spacer").font(SFont.ui(12, .medium)) }
                .foregroundStyle(SettingsColors.muted(scheme))
                .padding(.horizontal, 6).frame(height: 22).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .draggable("spacer-new")
        .accessibilityLabel("Add spacer")
    }

    private func chip(_ key: String, token: String, line: String) -> some View {
        let id = SidebarRowLayout.id(token)
        let name = SidebarRowLayout.label(id)
        let form = SidebarRowLayout.form(token)
        let index = layout[line: line].firstIndex(of: token) ?? 0
        return Menu {
            if let forms = SidebarRowLayout.forms[id] {
                Section("Show \(name) as") {
                    ForEach(forms, id: \.self) { f in
                        Button { layout.setForm(id, f) } label: {
                            if f == form { Label(SidebarRowLayout.formLabel(f), systemImage: "checkmark") } else { Text(SidebarRowLayout.formLabel(f)) }
                        }
                    }
                }
            }
            ForEach(["top", "middle", "bottom"], id: \.self) { l in
                if l != line { Button("Move to \(SidebarRowLayout.lineNames[l] ?? l)") { layout.move(key, to: l) } }
            }
            if line != "hidden" && id != "title" { Button(id == "spacer" ? "Remove" : "Hide") { layout.move(key, to: "hidden") } }
            if line != "hidden" {
                if index > 0 { Button("Move left") { layout.move(key, to: line, index: index - 1) } }
                if index < layout[line: line].count - 1 { Button("Move right") { layout.move(key, to: line, index: index + 1) } }
            }
        } label: {
            HStack(spacing: 4) {
                Text(name).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                if let form { Text(SidebarRowLayout.formLabel(form)).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)) }
            }
            .padding(.horizontal, 8).frame(height: 22)
            .background(SettingsColors.kbd(scheme), in: RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .draggable(key) {
            Text(name).font(SFont.ui(12, .medium)).padding(.horizontal, 8).frame(height: 22)
                .onAppear { AccessibilityNotification.Announcement("Picked up \(name).").post() }
        }
        .accessibilityLabel("Move \(name)")
        .accessibilityHint("Use the arrow keys to move this item: left and right within its line, up and down to another line.")
    }

    // ── Hauteur ──

    /// T3 `Ws` : « Row height », Fit each thread (lignes vides repliées) / Same height (Middle et Bottom gardées).
    private var rowHeight: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Row height").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            HStack(spacing: 8) {
                heightOption("Fit each thread", same: false)
                heightOption("Same height", same: true)
            }
        }
    }

    private func heightOption(_ title: String, same: Bool) -> some View {
        let on = layout.keep.isEmpty == !same
        return Button { layout.keep = same ? ["middle", "bottom"] : [] } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle").font(.system(size: 12))
                Text(title).font(SFont.ui(13))
                Spacer()
            }
            .foregroundStyle(SettingsColors.strong(scheme))
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? T3SettingsView.accent.opacity(0.6) : SettingsColors.fieldBorder(scheme)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
