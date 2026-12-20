import AppKit
import FondationKit
import SwiftUI

/// Ligne sous le titre de l'écran "nouveau thread" :
/// - brouillon dans un projet : lien "or start without a project" (infobulle ⌥⌘N) ;
/// - brouillon sans projet : sélecteur "No project" pour rattacher le brouillon à un projet.
///   Le sélecteur est le panneau `ProjectPickerPanel` (lignes de la palette ⌘K), dessiné dans la fenêtre.
struct NoProjectSubtitle: View {
    @Environment(\.colorScheme) private var scheme
    let project: Project?
    let projects: [Project]
    let shortcut: String
    let onPick: (String) -> Void
    let onStartWithout: () -> Void
    let onAdd: () -> Void
    @State private var hover = false
    /// FONDATION_OPEN_MENU=projectpicker : ouvert au lancement (captures).
    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "projectpicker"

    var body: some View {
        Group {
            if project?.isNoProject == true {
                Button { open.toggle() } label: {
                    HStack(spacing: 4) {
                        Text("No project").font(.system(size: 14, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).opacity(hover || open ? 1 : 0.6)
                    }
                    .foregroundStyle(hover || open ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).fixedSize()
                .help("Choose a project")
                .accessibilityLabel("No project")
                .fPopover(isPresented: $open, id: "draft-no-project-picker", placement: .belowLeading, gap: 6, dx: -12) {
                    ProjectPickerPanel(projects: projects, currentId: Project.noProjectId, noProjectShortcut: shortcut,
                                       onPick: { id in open = false; onPick(id) },
                                       onNoProject: { open = false },
                                       onAdd: { open = false; onAdd() },
                                       onClose: { open = false })
                }
            } else if project != nil {
                Button(action: onStartWithout) {
                    Text("or start without a project").font(.system(size: 14, weight: .medium))
                        .foregroundStyle(hover ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                }
                .buttonStyle(.plain)
                .help(shortcut.isEmpty ? "New thread without a project" : shortcut)
                .accessibilityLabel("or start without a project")
            }
        }
        .onHover { hover = $0 }
    }
}

/// Sélecteur de projet du brouillon, au style de la liste « Projects » de la palette ⌘K :
/// champ de recherche, section « Projects », lignes icône + nom + « Current · Local · chemin » + raccourci,
/// ligne « No project », « Add a project… », flèches / Entrée / Échap et pied de touches.
/// ⌘1 à ⌘9 choisissent les neuf premiers projets (via `ModelPickerJump`, qui coupe `thread.jump.N`
/// pendant que le panneau est ouvert, comme pour le picker de modèle).
struct ProjectPickerPanel: View {
    @Environment(\.colorScheme) private var scheme
    let projects: [Project]
    /// Projet du brouillon (`Project.noProjectId` pour « No project »).
    let currentId: String?
    let noProjectShortcut: String
    let onPick: (String) -> Void
    let onNoProject: () -> Void
    let onAdd: () -> Void
    let onClose: () -> Void

    @State private var query = ""
    @State private var highlight = 0
    @State private var keys = PaletteKeys()
    @FocusState private var focused: Bool

    enum Row: Identifiable {
        case project(Project, jump: Int?)
        case noProject
        case add
        var id: String {
            switch self {
            case .project(let p, _): return "project:" + p.id
            case .noProject: return "no-project"
            case .add: return "add-project"
            }
        }
    }

    private var isNoProjectCurrent: Bool { currentId == nil || currentId == Project.noProjectId }

    /// Ordre de la palette : projet courant d'abord, « No project », les autres projets, puis l'ajout.
    private var allRows: [Row] {
        let list = projects.filter { !$0.isNoProject }
        let jumps = Dictionary(list.enumerated().map { ($0.element.id, $0.offset < 9 ? $0.offset + 1 : nil) }, uniquingKeysWith: { first, _ in first }) // a duplicate id from the server must not crash
        let current = list.first { $0.id == currentId }
        var rows: [Row] = []
        if let current { rows.append(.project(current, jump: jumps[current.id] ?? nil)) }
        rows.append(.noProject)
        rows += list.filter { $0.id != current?.id }.map { .project($0, jump: jumps[$0.id] ?? nil) }
        rows.append(.add)
        return rows
    }

    private var rows: [Row] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return allRows }
        return allRows.filter { r in
            let hay: String
            switch r {
            case .project(let p, _): hay = p.name + " " + p.rootPath
            case .noProject: hay = "No project without none"
            case .add: hay = "Add a project new folder"
            }
            return q.split(separator: " ").allSatisfy { hay.localizedCaseInsensitiveContains($0) }
        }
    }

    var body: some View {
        let list = rows
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                FIcon(name: .search, size: 16, color: FStyle.fgMuted(scheme)).padding(.leading, 9)
                TextField("", text: $query, prompt: Text("Search projects...").foregroundColor(FStyle.fgMuted(scheme)))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(FStyle.fg(scheme))
                    .padding(.leading, 7)
                    .focused($focused)
                    .accessibilityLabel("Search projects")
                    .onChange(of: query) { _, _ in highlight = 0 }
                    .onSubmit { run(highlight, in: list) }
                    .onExitCommand { onClose() }
            }
            .frame(height: 36)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) { Rectangle().fill(PaletteColor.footerBorder(scheme)).frame(height: 1) }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if list.isEmpty {
                            Text("No projects found").font(.system(size: 14)).foregroundStyle(FStyle.fgMuted(scheme))
                                .frame(maxWidth: .infinity).padding(.vertical, 24)
                        } else {
                            Text("Projects").font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        }
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, r in
                            row(r, highlighted: i == highlight) { run(i, in: list) }
                                .id(r.id)
                                .onHover { if $0 { highlight = i } }
                        }
                    }
                    .padding(.leading, 8)
                    .padding(.trailing, 14)
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(list.count) * 46 + 52, 360))
                .onChange(of: highlight) { _, i in if list.indices.contains(i) { proxy.scrollTo(list[i].id) } }
            }
            footer
        }
        .frame(width: 520)
        .padding(1)
        .background(PaletteColor.panel(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PaletteColor.panelBorder(scheme), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.18), radius: 18, y: 12)
        .onAppear {
            query = ""; highlight = 0
            // Le composer (NSTextView) garde le premier répondeur : on le libère avant de focaliser le champ.
            DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil); focused = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { focused = true }
            keys.onDown = { move(1) }
            keys.onUp = { move(-1) }
            keys.install()
            ModelPickerJump.shared.retain { n in
                if let r = allRows.first(where: { if case .project(_, let j) = $0 { return j == n }; return false }),
                   case .project(let p, _) = r { onPick(p.id) }
            }
        }
        .onDisappear { keys.uninstall(); ModelPickerJump.shared.release() }
    }

    @ViewBuilder
    private func row(_ r: Row, highlighted: Bool, action: @escaping () -> Void) -> some View {
        switch r {
        case .project(let p, let jump):
            let current = p.id == currentId
            line(highlighted: highlighted, height: 46, action: action,
                 icon: AnyView(ProjectIconView(projectId: p.id, name: p.name, size: 16)),
                 title: p.name,
                 subtitle: (current ? "Current · " : "") + "Local · " + p.rootPath,
                 shortcut: jump.map { "⌘\($0)" } ?? "",
                 label: p.name + (current ? ", current project" : ""))
        case .noProject:
            line(highlighted: highlighted, height: isNoProjectCurrent ? 46 : 32, action: { onNoProject() },
                 icon: AnyView(RoundedRectangle(cornerRadius: 3).strokeBorder(FStyle.fgMuted(scheme), style: StrokeStyle(lineWidth: 1.2, dash: [2, 2]))
                    .frame(width: 14, height: 14).frame(width: 16, height: 16)),
                 title: "No project",
                 subtitle: isNoProjectCurrent ? "Current" : nil,
                 shortcut: noProjectShortcut,
                 label: "No project" + (isNoProjectCurrent ? ", current" : ""))
        case .add:
            line(highlighted: highlighted, height: 32, action: action,
                 icon: AnyView(Image(systemName: "plus").font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme)).frame(width: 16, height: 16)),
                 title: "Add a project…", subtitle: nil, shortcut: "", label: "Add a project")
        }
    }

    /// Ligne de la palette (CommandPaletteView.row) : 32 pt, 46 pt avec un sous-titre.
    private func line(highlighted: Bool, height: CGFloat, action: @escaping () -> Void, icon: AnyView, title: String,
                      subtitle: String?, shortcut: String, label: String) -> some View {
        FMenuItem(highlighted: highlighted, highlight: 0.04, radius: 8, height: height, action: action) { _ in
            HStack(alignment: subtitle == nil ? .center : .top, spacing: 8) {
                icon.padding(.top, subtitle == nil ? 0 : 2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 14)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.system(size: 12)).foregroundStyle(PaletteColor.subtitle(scheme))
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
                if !shortcut.isEmpty {
                    Text(shortcut).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(maxHeight: .infinity, alignment: .center)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, subtitle == nil ? 0 : 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
        }
    }

    /// Pied de la palette : "↑↓ Navigate", "Enter Select", "Esc Close".
    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) { PaletteKbd(symbol: "arrow.up"); PaletteKbd(symbol: "arrow.down"); foot("Navigate") }
            HStack(spacing: 4) { PaletteKbd(text: "Enter"); foot("Select") }
            HStack(spacing: 4) { PaletteKbd(text: "Esc"); foot("Close") }
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: 41)
        .background(PaletteColor.footer(scheme))
        .overlay(alignment: .top) { Rectangle().fill(PaletteColor.footerBorder(scheme)).frame(height: 1) }
    }

    private func foot(_ s: String) -> some View { Text(s).font(.system(size: 14)).foregroundStyle(PaletteColor.muted(scheme)) }

    private func move(_ d: Int) {
        let n = rows.count
        guard n > 0 else { return }
        highlight = (highlight + d + n) % n
    }

    private func run(_ i: Int, in list: [Row]) {
        guard list.indices.contains(i) else { return }
        switch list[i] {
        case .project(let p, _): p.id == currentId ? onClose() : onPick(p.id)
        case .noProject: onNoProject()
        case .add: onAdd()
        }
    }
}

/// Écran sans aucun projet (NoProjectsHero) : "What should we work on?",
/// "Add a project, or start without one.", boutons "Add project" (primaire) et "Start without a project".
struct NoProjectsHero: View {
    @Environment(\.colorScheme) private var scheme
    let onAdd: () -> Void
    let onStartWithout: () -> Void
    /// Shows the block at once, without the fade in (still renders).
    var still = false
    @State private var hoverAdd = false
    @State private var hoverStart = false
    @State private var appeared = false

    var body: some View {
        ZStack {
            // Soft accent light behind the wordmark, same treatment as the iPhone new chat hero: a
            // blurred shape at low opacity, so it has no edge and reads as light, not a stain. It sits
            // in a pane-filling frame: a fixed frame set the column's minimum width, so a 1300 pt
            // window overflowed (sidebar slid under the traffic lights, right panel cut off).
            Ellipse()
                .fill(OnbColor.accent(scheme).opacity(scheme == .dark ? 0.10 : 0.07))
                .frame(width: 420, height: 200)
                .blur(radius: 80)
                .offset(y: -80)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                // Brand as text, the same two-tone wordmark as the sidebar title, not the app icon.
                FondationWordmark(size: 28)
                    .padding(.bottom, 30)
                Text("What should we work on?")
                    .font(.system(size: 32, weight: .semibold))
                    .kerning(-0.8)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(FStyle.fg(scheme))
                    .padding(.bottom, 8)
                Text("Add a project, or start without one.")
                    .font(.system(size: 15))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(FStyle.fgMuted(scheme))
                    .padding(.bottom, 28)
                HStack(spacing: 10) {
                    Button(action: onAdd) {
                        Label("Add project", systemImage: "plus")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(OnbColor.onAccent(scheme))
                            .padding(.horizontal, 16).frame(height: 36)
                            .background(OnbColor.accent(scheme).opacity(hoverAdd ? 0.88 : 1),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .shadow(color: OnbColor.accent(scheme).opacity(0.35), radius: hoverAdd ? 12 : 6, y: 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hoverAdd = $0 }
                    .accessibilityLabel("Add project")
                    .accessibilityIdentifier("fd.empty.addProject")
                    Button(action: onStartWithout) {
                        Label("Start without a project", systemImage: "square.dashed")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(FStyle.fg(scheme))
                            .padding(.horizontal, 16).frame(height: 36)
                            .background(FStyle.fg(scheme).opacity(hoverStart ? 0.08 : 0.04),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FStyle.border(scheme), lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hoverStart = $0 }
                    .accessibilityLabel("Start without a project")
                }
                .animation(.easeOut(duration: 0.15), value: hoverAdd)
                .animation(.easeOut(duration: 0.15), value: hoverStart)
            }
            .opacity(appeared || still ? 1 : 0)
            .offset(y: appeared || still ? 0 : 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .onAppear { withAnimation(.easeOut(duration: 0.35)) { appeared = true } }
    }
}
