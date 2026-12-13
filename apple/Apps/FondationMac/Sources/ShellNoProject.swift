import FondationKit
import SwiftUI

/// Ligne sous le titre de l'écran "nouveau thread" (T3 ThreadRouteView) :
/// - brouillon dans un projet : lien "or start without a project" (infobulle ⌥⌘N) ;
/// - brouillon sans projet : sélecteur "No project" pour rattacher le brouillon à un projet.
struct NoProjectSubtitle: View {
    @Environment(\.colorScheme) private var scheme
    let project: Project?
    let projects: [Project]
    let shortcut: String
    let onPick: (String) -> Void
    let onStartWithout: () -> Void
    let onAdd: () -> Void
    @State private var hover = false

    var body: some View {
        Group {
            if project?.isNoProject == true {
                Menu {
                    ForEach(projects) { p in Button(p.name) { onPick(p.id) } }
                    if !projects.isEmpty { Divider() }
                    Button("Add a project…", action: onAdd)
                } label: {
                    Text("No project").font(.system(size: 14, weight: .medium))
                        .foregroundStyle(hover ? T3.fg(scheme) : T3.fgMuted(scheme))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("No project")
            } else if project != nil {
                Button(action: onStartWithout) {
                    Text("or start without a project").font(.system(size: 14, weight: .medium))
                        .foregroundStyle(hover ? T3.fg(scheme) : T3.fgMuted(scheme))
                }
                .buttonStyle(.plain)
                .help(shortcut.isEmpty ? "New thread without a project" : shortcut)
                .accessibilityLabel("or start without a project")
            }
        }
        .onHover { hover = $0 }
    }
}

/// Écran T3 sans aucun projet (NoProjectsHero) : "What should we work on?",
/// "Add a project, or start without one.", boutons "Add project" (primaire) et "Start without a project".
struct NoProjectsHero: View {
    @Environment(\.colorScheme) private var scheme
    let onAdd: () -> Void
    let onStartWithout: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("What should we work on?")
                .font(.system(size: 30, weight: .semibold))
                .kerning(-0.75)
                .foregroundStyle(T3.fg(scheme))
                .padding(.bottom, 6)
            Text("Add a project, or start without one.")
                .font(.system(size: 14))
                .foregroundStyle(T3.fgMuted(scheme))
                .padding(.bottom, 24)
            HStack(spacing: 8) {
                Button(action: onAdd) {
                    Label("Add project", systemImage: "plus")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(Color(red: 0.16, green: 0.39, blue: 0.96), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add project")
                Button(action: onStartWithout) {
                    Label("Start without a project", systemImage: "square.dashed")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(T3.fg(scheme))
                        .padding(.horizontal, 8).frame(height: 28)
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(T3.border(scheme), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Start without a project")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
