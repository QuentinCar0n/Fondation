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

/// The "…" menu of a memory in any list. The question before a deletion belongs to it, so it points
/// at the row it is about.
struct CentralMemoryActions<Items: View>: View {
    let model: CentralMemoryModel
    let memory: CentralMemory
    let size: CGFloat
    var id = "central-memory-actions"
    @ViewBuilder let items: Items
    @State private var asking = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        CentralMemoryMenu {
            items
            Divider()
            Button(role: .destructive) { asking = true } label: { Label("Delete", systemImage: "trash") }
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Memory actions")
        .accessibilityIdentifier(id)
        .popover(isPresented: $asking) {
            CentralMemoryDeleteQuestion(text: memory.text, line: model.deletionLine(memory)) { yes in
                asking = false
                if yes { Task { await model.delete(memory) } }
            }
            // At the accessibility sizes the question is taller than the room around a row, and than half
            // the screen, where "Delete" was cut.
            .presentationCompactAdaptation(typeSize.isAccessibilitySize ? .sheet : .popover)
            .presentationDetents([.large])
        }
    }
}

/// Asks before a memory is deleted: which one, and what goes with it.
struct CentralMemoryDeleteQuestion: View {
    let text: String
    let line: String
    let answer: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Delete this memory?").textFont(15, weight: .semibold).foregroundStyle(FStyle.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            // VoiceOver reads the whole memory, not the two lines.
            Text(text).textFont(14).foregroundStyle(FStyle.text(scheme))
                .lineLimit(2).truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(text)
                .accessibilityIdentifier("central-memory-delete-text")
            Text(line).textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            let buttons = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            buttons {
                button("Cancel", nil, FStyle.fg(scheme)) { answer(false) }
                    .keyboardShortcut(.cancelAction)
                button("Delete", .destructive, .red) { answer(true) }
                    .accessibilityIdentifier("central-memory-delete-confirm")
            }
            .padding(.top, 4)
        }
        .padding(18)
        // The ideal width gives a popover its size, the largest one lets a sheet fill the screen.
        .frame(idealWidth: typeSize.isAccessibilitySize ? 380 : 300, maxWidth: typeSize.isAccessibilitySize ? .infinity : 300, alignment: .leading)
    }

    private func button(_ title: String, _ role: ButtonRole?, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Text(title).textFont(14, weight: .semibold).foregroundStyle(color)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .centralMemoryGlass(Capsule(style: .continuous), interactive: true)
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
