import Foundation
import SwiftUI

// The line that says which artifact a message asks to change (#31), last line of the message:
//   [Artifact art_0193…, version 3, "Focus this week"]
//   [Artifact art_0193…, version 3, "Focus this week", block "Focus per day" (block-2)]
// The agent reads it; the conversation shows it as a chip.

public struct ArtifactReference: Equatable, Hashable, Sendable {
    public struct Block: Equatable, Hashable, Sendable {
        public let label: String
        public let id: String
    }

    public let id: String
    public let version: Int
    public let title: String
    public let block: Block?

    public init(id: String, version: Int, title: String, block: Block? = nil) {
        self.id = id
        self.version = version
        self.title = title
        self.block = block
    }

    /// Titles and labels come from an agent or a page: one line, no quote that would end the field.
    private static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\"", with: "'").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public var line: String {
        let place = block.map { ", block \"\(Self.clean($0.label))\" (\(Self.clean($0.id)))" } ?? ""
        return "[Artifact \(id), version \(version), \"\(Self.clean(title))\"\(place)]"
    }

    /// The message to send for a change asked in the viewer.
    public func message(_ words: String) -> String {
        words.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + line
    }

    /// The artifact named by the last line of a message, and the message without that line.
    public static func extract(_ text: String) -> (reference: ArtifactReference?, rest: String) {
        guard text.contains("[Artifact art_") else { return (nil, text) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = trimmed.lastIndex(of: "\n").map { trimmed.index(after: $0) } ?? trimmed.startIndex
        guard let reference = parse(trimmed[start...]) else { return (nil, text) }
        return (reference, trimmed[..<start].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The same for a text that goes back to a composer, where messages may have been joined: every such
    /// line leaves, wherever it is, and the last one is the artifact.
    public static func takeOut(_ text: String) -> (reference: ArtifactReference?, words: String) {
        guard text.contains("[Artifact art_") else { return (nil, text) }
        var found: ArtifactReference?
        var kept: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let reference = parse(line) else { kept.append(line); continue }
            found = reference
            while let last = kept.last, last.allSatisfy(\.isWhitespace) { kept.removeLast() }
        }
        guard let found else { return (nil, text) }
        return (found, kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parse(_ line: Substring) -> ArtifactReference? {
        guard let m = line.wholeMatch(of: /\[Artifact (art_[A-Za-z0-9]+), version (\d{1,9}), "([^"]*)"(?:, block "([^"]*)" \(([^)]*)\))?\]/),
              let version = Int(m.2) else { return nil }
        let block = m.4.flatMap { label in m.5.map { Block(label: String(label), id: String($0)) } }
        return ArtifactReference(id: String(m.1), version: version, title: String(m.3), block: block)
    }
}

/// The artifact a message asks to change. A tap opens it when its card is loaded.
public struct ArtifactReferenceChip: View {
    let reference: ArtifactReference
    /// Outside a conversation: the store to look for the card in.
    var given: FondationStoreViewModel?
    /// Its own background. A place that draws one passes false.
    var filled = true
    @Environment(\.timelineStore) private var timeline

    public init(reference: ArtifactReference, store: FondationStoreViewModel? = nil, filled: Bool = true) {
        self.reference = reference
        given = store
        self.filled = filled
    }

    private var store: FondationStoreViewModel? { given ?? timeline }
    private var item: TurnItem? { store.flatMap { ArtifactLookup.item(artifactId: reference.id, in: $0) } }
    private var name: String { reference.block?.label ?? reference.title }

    public var body: some View {
        let item = item
        Button {
            if let item, let store { ArtifactViewerPresenter.open(item, store: store) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.on.rectangle").glyphFont(11, weight: .semibold).accessibilityHidden(true)
                Text(name).textFont(13).lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.primary.opacity(filled ? 0.08 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(item?.kind.artifact?.hasPage == true)
        .accessibilityLabel("Artifact, \(name)")
        .e2eMarker("fd.artifact.chip", value: reference.id)
    }
}

/// Finds the card of an artifact among the loaded pages.
@MainActor
enum ArtifactLookup {
    private static func pages(_ store: FondationStoreViewModel) -> [TimelinePage] {
        [store.currentPage, store.sideChatPage].compactMap { $0 }
    }

    static func item(artifactId: String, in store: FondationStoreViewModel) -> TurnItem? {
        for page in pages(store) {
            if let found = page.items.last(where: { $0.kind.artifact?.id == artifactId }) { return found }
        }
        return nil
    }

    /// The card shown by the viewer, as it is now. The first update in a fork gives the artifact
    /// another id on the same card, and an update after "Edit from here" makes another card.
    static func current(_ item: TurnItem, in store: FondationStoreViewModel) -> TurnItem? {
        for page in pages(store) where page.thread.id == item.threadId {
            if let same = page.items.last(where: { $0.id == item.id }) { return same }
        }
        return item.kind.artifact.flatMap { a in self.item(artifactId: a.id, in: store) }
    }
}
