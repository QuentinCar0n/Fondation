import AppKit
import FondationKit
import SwiftUI
import UniformTypeIdentifiers

// [BOT-8] Pieces of the New bot sheet (NewBotSheetView.swift).

/// A starting point: the tinted mascot, the title, one human sentence, the icons of the apps it
/// may use (never a bundle id), and the proactive mark.
struct NewBotTemplateCard: View {
    let template: BotTemplate
    let selected: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                BotTemplateFace(template, size: 40)
                Spacer(minLength: 0)
                if BotProactiveSettings.template(template) != nil {
                    Text("✦ Proactive").font(SFont.ui(11, .medium)).foregroundStyle(DataHue.accent.ink(scheme))
                        .help("Checks in and writes first")
                }
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(selected ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme).opacity(0.5))
            }
            Text(template.title).font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
            Text(BotCreationText.sentence(template)).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                .lineLimit(2, reservesSpace: true)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 4) {
                if template.presetApps.isEmpty {
                    Text("No apps yet").font(SFont.ui(11.5)).foregroundStyle(SettingsColors.muted(scheme))
                } else {
                    ForEach(template.presetApps, id: \.self) { id in
                        MacBotAppTile(bundleId: id, size: 18).help(MacBotApps.name(id))
                    }
                }
            }
            .frame(height: 18)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(SettingsColors.strong(scheme).opacity(selected ? 0.06 : 0.02)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(selected ? SettingsColors.strong(scheme) : SettingsColors.cardBorder(scheme), lineWidth: selected ? 1.5 : 1))
        .contentShape(Rectangle())
    }
}

/// One choice of a radio group, as a card with its sentence.
struct NewBotRadioCard: View {
    let title: String
    let detail: String
    let selected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    Text(detail).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SettingsColors.strong(scheme).opacity(selected ? 0.05 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(selected ? SettingsColors.strong(scheme).opacity(0.6) : SettingsColors.cardBorder(scheme), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// "Can use": the allowed apps as icon chips, and a `plus` menu with the open apps and a
/// chooser for any app on disk.
struct NewBotAppChips: View {
    @Binding var apps: [String]
    let openApps: [(id: String, name: String)]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ForgeFlowLayout(spacing: 6) {
            ForEach(apps, id: \.self) { id in
                HStack(spacing: 5) {
                    MacBotAppTile(bundleId: id, size: 16)
                    Text(MacBotApps.name(id)).font(SFont.ui(12.5)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
                    Button { apps.removeAll { $0 == id } } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Remove \(MacBotApps.name(id))")
                }
                .padding(.leading, 5).padding(.trailing, 8).frame(height: 26)
                .background(Capsule().fill(SettingsColors.strong(scheme).opacity(0.06)))
                .help(id)
            }
            Menu {
                let open = openApps.filter { !apps.contains($0.id) }
                if open.isEmpty { Text("No other app is open") }
                ForEach(open, id: \.id) { app in
                    Button(app.name) { add(app.id) }
                }
                Divider()
                Button("Choose an app…") { chooseApp() }
            } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(SettingsColors.strong(scheme).opacity(0.06)))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Add an app")
            .help("Add an app")
        }
        if apps.isEmpty {
            Text("No apps yet. Add some now or later in its settings.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        }
    }

    private func add(_ id: String) {
        guard !id.isEmpty, !apps.contains(id) else { return }
        apps.append(id)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.prompt = "Allow"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier { add(id) }
    }
}
