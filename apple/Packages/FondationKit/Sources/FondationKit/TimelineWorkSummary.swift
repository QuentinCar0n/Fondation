import SwiftUI

/// Chiffres d'un pli "Worked for" : commandes, outils, fichiers touchés, lignes ajoutées et retirées, échecs.
/// Partagé par le Mac ; l'iPhone a sa propre copie (`WorkedForStats`, MobileChrome.swift) avec le même calcul.
public struct TimelineWorkStats: Equatable, Sendable {
    public var commands = 0
    public var failed = 0
    public var files = 0
    public var added = 0
    public var removed = 0
    public var tools = 0
    /// Of the steps counted here, those that have not ended.
    public var running = 0

    public init(_ items: [TurnItem]) {
        var paths = Set<String>()
        for it in items {
            switch it.kind.type {
            case "command_execution":
                commands += 1
                if let c = it.kind.exitCode, c != 0 { failed += 1 }
            case "file_change":
                paths.insert(it.kind.path ?? it.id)
                added += Int(it.kind.added ?? 0)
                removed += Int(it.kind.removed ?? 0)
            case "dynamic_tool", "mcp_tool_call", "web_search", "file_search":
                tools += 1
            default: continue
            }
            if it.stepState == .running { running += 1 }
        }
        files = paths.count
    }

    public var isEmpty: Bool { commands == 0 && tools == 0 && files == 0 && failed == 0 }
}

/// Résumé compact en icônes, à droite de "Worked for Xs" (façon Claude Code et Codex) :
/// terminal N, outils N, fichiers N +a −r, échecs N. Rien quand le pli ne contient aucun de ces éléments.
public struct TimelineWorkSummary: View {
    @Environment(\.colorScheme) private var scheme
    let stats: TimelineWorkStats

    public init(stats: TimelineWorkStats) { self.stats = stats }

    public var body: some View {
        HStack(spacing: 8) {
            if stats.commands > 0 {
                Label { Text("\(stats.commands)") } icon: { Image(systemName: "terminal") }
                    .accessibilityLabel("\(stats.commands) \(stats.commands == 1 ? "command" : "commands")")
            }
            if stats.tools > 0 {
                Label { Text("\(stats.tools)") } icon: { Image(systemName: "wrench.and.screwdriver") }
                    .accessibilityLabel("\(stats.tools) \(stats.tools == 1 ? "tool" : "tools")")
            }
            if stats.files > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "doc")
                    Text("\(stats.files)")
                    if stats.added > 0 { Text("+\(stats.added)").foregroundStyle(FStyle.diffAdded.opacity(0.9)) }
                    if stats.removed > 0 { Text("\u{2212}\(stats.removed)").foregroundStyle(FStyle.diffRemoved.opacity(0.9)) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(stats.files) \(stats.files == 1 ? "file" : "files"), \(stats.added) added, \(stats.removed) removed")
            }
            if stats.failed > 0 {
                Label { Text("\(stats.failed)") } icon: { Image(systemName: "xmark.circle") }
                    .foregroundStyle(FondationPalette.diffRed.opacity(0.85))
                    .accessibilityLabel("\(stats.failed) failed")
            }
        }
        .labelStyle(TimelineWorkSummaryLabelStyle())
        .textFont(12, weight: .regular).monospacedDigit()
        .foregroundStyle(FStyle.textDim(scheme))
        .lineLimit(1)
    }
}

private struct TimelineWorkSummaryLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.icon.textFont(10.5); configuration.title }
    }
}

public enum TimelineLatestAssistant {
    /// Dernière réponse assistant terminée du fil (hors tour en cours), seule à garder sa barre d'actions visible.
    public static func id(items: [TurnItem], workingRunId: String?) -> String? {
        guard let last = items.last(where: { $0.kind.type == "assistant_message" }) else { return nil }
        if last.kind.streaming == true || (workingRunId != nil && last.runId == workingRunId) { return nil }
        return last.id
    }
}
