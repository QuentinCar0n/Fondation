import FondationKit
import SwiftUI
import UIKit

// [ios-screens] T3 iOS NewTaskContextPickerScreens.tsx, NewTaskEnvironmentPickerRouteScreen (route
// NewTaskEnvironment, "new/draft/environment") et la commande "Choose environment, <label>, Connected|Offline"
// de la ligne de contexte du brouillon (NewTaskDraftScreen.tsx:905).
// Écran "Environment" : sections "Pinned" / "Other environments" quand un environnement est épinglé,
// lignes radio "<titre>, <état>" (coche si choisi), "Pin <titre>" / "Unpin <titre>",
// "Show connection details for <titre>" / "Hide connection details for <titre>", et "Reconnect now"
// dans le détail tant que l'environnement n'est pas connecté. Choisir un environnement y bascule l'app
// (Fondation garde une seule connexion au démon) puis revient au brouillon.

struct MobileScreensEnvironmentChip: View {
    var store: FondationStoreViewModel
    private let envs = MobileEnvironmentStore.shared

    private var label: String {
        (store.isConnected ? store.shell?.environment.name : nil)
            ?? envs.saved.first { $0.url == store.baseURL.absoluteString }?.label
            ?? "Environment" // [threads-B1] T3 NewTaskDraftScreen selectedEnvironmentLabel ?? "Environment"
    }

    var body: some View {
        Button { MobileScreens.push(.environmentPicker) } label: {
            HStack(spacing: 5) {
                Image(systemName: "desktopcomputer").font(.system(size: 12))
                Text(label).font(.system(size: 13, weight: .medium)).lineLimit(1)
                if !store.isConnected { Circle().fill(T3M.danger).frame(width: 6, height: 6) }
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(T3M.muted)
            .padding(.horizontal, 8).frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Choose environment, \(label), \(store.isConnected ? "Connected" : "Offline")")
    }
}

struct MobileScreensEnvironmentPicker: View {
    @Bindable var store: FondationStoreViewModel
    private let envs = MobileEnvironmentStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: Set<String> = []
    @State private var switching: String?

    var body: some View {
        let pinned = envs.saved.filter(\.pinned)
        let others = envs.saved.filter { !$0.pinned }
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !pinned.isEmpty {
                    section("Pinned", pinned)
                    if !others.isEmpty { section("Other environments", others) }
                } else {
                    surface(envs.saved)
                }
            }
            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 32)
        }
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("Environment")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { envs.syncCurrent(url: store.baseURL, label: store.isConnected ? store.shell?.environment.name : nil) }
    }

    private func section(_ title: String, _ items: [MobileSavedEnvironment]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 12, weight: .bold)).foregroundStyle(T3M.muted).padding(.horizontal, 4)
            surface(items)
        }
    }

    private func surface(_ items: [MobileSavedEnvironment]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, env in
                row(env)
                if i < items.count - 1 { Divider().overlay(T3M.borderSubtle) }
            }
        }
        .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func status(_ env: MobileSavedEnvironment) -> (text: String, color: Color) {
        let active = env.url == store.baseURL.absoluteString
        if active && store.isConnected { return ("Connected", T3M.emerald) }
        if active { return ("Connecting…", T3M.warning) }
        return ("Offline", T3M.tertiary)
    }

    private func row(_ env: MobileSavedEnvironment) -> some View {
        let selected = env.url == store.baseURL.absoluteString
        let st = status(env)
        let open = expanded.contains(env.id)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button { choose(env) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "desktopcomputer").font(.system(size: 18)).foregroundStyle(T3M.muted).frame(width: 24)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(env.label).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                            HStack(spacing: 6) {
                                Circle().fill(st.color).frame(width: 6, height: 6)
                                Text(st.text).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(2)
                            }
                        }
                        Spacer(minLength: 4)
                        if switching == env.id { ProgressView().controlSize(.small) }
                        else if selected { Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg) }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .frame(minHeight: 64)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(switching != nil)
                .accessibilityLabel("\(env.label), \(st.text)")
                .accessibilityAddTraits(selected ? [.isSelected] : [])

                Button { envs.setPinned(env.id, !env.pinned); UISelectionFeedbackGenerator().selectionChanged() } label: {
                    Image(systemName: "pin").font(.system(size: 14))
                        .foregroundStyle(env.pinned ? T3M.fg : T3M.muted)
                        .opacity(env.pinned ? 1 : 0.45)
                        .frame(minWidth: 40, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(env.pinned ? "Unpin \(env.label)" : "Pin \(env.label)")
                .accessibilityAddTraits(env.pinned ? .isSelected : [])

                Button { if open { expanded.remove(env.id) } else { expanded.insert(env.id) } } label: {
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 13)).foregroundStyle(T3M.muted)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open ? "Hide connection details for \(env.label)" : "Show connection details for \(env.label)")
            }
            if open {
                VStack(alignment: .leading, spacing: 12) {
                    Text(env.url).font(.system(size: 14)).foregroundStyle(T3M.muted).textSelection(.enabled)
                    if !(selected && store.isConnected) {
                        Button { if let u = URL(string: env.url) { store.reconnect(to: u) } } label: {
                            Text("Reconnect now").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(T3M.primary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
    }

    private func choose(_ env: MobileSavedEnvironment) {
        UISelectionFeedbackGenerator().selectionChanged()
        guard env.url != store.baseURL.absoluteString else { dismiss(); return }
        guard let u = URL(string: env.url) else { return }
        switching = env.id
        store.reconnect(to: u)
        switching = nil
        dismiss()
    }
}
