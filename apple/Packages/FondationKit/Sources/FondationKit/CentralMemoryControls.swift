import SwiftUI

// Contrôles de la section Memories (#15) avec un remplaçant dessiné pour les captures hors écran
// (ImageRenderer ne dessine pas les contrôles AppKit et UIKit).

/// Onglets Memories / Pending : capsule Liquid Glass, l'onglet choisi en plein.
struct CentralMemoryTabs: View {
    @Binding var tab: CentralMemoryModel.Tab
    let pendingCount: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            segment(.memories, "Memories")
            segment(.pending, pendingCount > 0 ? "Pending \(pendingCount)" : "Pending")
        }
        .padding(3)
        .centralMemoryGlass(Capsule(style: .continuous))
    }

    private func segment(_ t: CentralMemoryModel.Tab, _ title: String) -> some View {
        let on = tab == t
        return Button { tab = t } label: {
            Text(title)
                .textFont(13, weight: on ? .semibold : .medium)
                .foregroundStyle(on ? FStyle.canvas(scheme) : FStyle.fg(scheme))
                .lineLimit(1)
                // At the largest text sizes the name and the count shrink, they are never cut.
                .minimumScaleFactor(0.5)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(on ? FStyle.fg(scheme) : Color.clear, in: Capsule(style: .continuous))
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct CentralMemorySwitch: View {
    @Binding var isOn: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if ConversationMemorySettingsView.offscreen {
            Capsule().fill(isOn ? Color.green : FStyle.pill(scheme))
                .frame(width: 38, height: 22)
                .overlay(alignment: isOn ? .trailing : .leading) { Circle().fill(.white).padding(2) }
        } else {
            Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch)
        }
    }
}

struct CentralMemoryField: View {
    let prompt: String
    @Binding var text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if ConversationMemorySettingsView.offscreen {
            Text(text.isEmpty ? prompt : text)
                .foregroundStyle(text.isEmpty ? FStyle.textMuted(scheme) : FStyle.text(scheme))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            TextField(prompt, text: $text).textFieldStyle(.plain)
        }
    }
}

/// Menu « … » d'un souvenir.
struct CentralMemoryMenu<Items: View>: View {
    @ViewBuilder let items: Items
    @Environment(\.colorScheme) private var scheme

    init(@ViewBuilder items: () -> Items) { self.items = items() }

    private var glyph: some View {
        Image(systemName: "ellipsis").glyphFont(14, weight: .semibold)
            .foregroundStyle(FStyle.textMuted(scheme))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
    }

    var body: some View {
        if ConversationMemorySettingsView.offscreen {
            glyph
        } else {
            Menu { items } label: { glyph }
                .menuStyle(.button).buttonStyle(.plain)
                .menuIndicator(.hidden)
        }
    }
}

/// Barre de progression dessinée (rendue aussi hors écran).
struct CentralMemoryProgress: View {
    let value: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(FStyle.pill(scheme))
                Capsule().fill(FStyle.fg(scheme)).frame(width: max(4, g.size.width * min(1, max(0, value))))
            }
        }
        .frame(height: 4)
        .accessibilityElement()
        .accessibilityLabel("Download progress")
        .accessibilityValue("\(Int(value * 100)) percent")
    }
}

extension View {
    /// Asks before a memory is deleted, the same way wherever a memory is shown.
    func centralMemoryDeletion(_ memory: Binding<CentralMemory?>, _ model: CentralMemoryModel) -> some View {
        confirmationDialog("Delete this memory?", isPresented: Binding(get: { memory.wrappedValue != nil }, set: { if !$0 { memory.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: memory.wrappedValue) { m in
            Button("Delete", role: .destructive) { Task { await model.delete(m) } }
                .accessibilityIdentifier("central-memory-delete-confirm")
            Button("Cancel", role: .cancel) {}
        } message: { m in
            Text(model.deletionLine(m))
        }
    }

    /// Liquid Glass pour les contrôles de la section Memories, une capsule pleine hors écran.
    @ViewBuilder
    func centralMemoryGlass<S: InsettableShape>(_ shape: S, interactive: Bool = false) -> some View {
        if ConversationMemorySettingsView.offscreen {
            CentralMemoryOffscreenFill(shape: shape, content: self)
        } else {
            self.fondationGlass(shape, interactive: interactive)
        }
    }
}

private struct CentralMemoryOffscreenFill<S: InsettableShape, C: View>: View {
    let shape: S
    let content: C
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        content.background(FStyle.cardBg(scheme), in: shape).overlay(shape.strokeBorder(FStyle.cardBorder(scheme), lineWidth: 1))
    }
}
