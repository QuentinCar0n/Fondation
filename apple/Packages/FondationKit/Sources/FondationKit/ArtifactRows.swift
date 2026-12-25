import Foundation

// Artifacts of one message in the timeline (#30). An agent that makes three artifacts sends a tool
// call before each: without this, three cards alternate with three "Worked for" folds. The cards
// that only work separates come together, after that work, and are drawn as one group. The images,
// videos and sounds of several calls (#29) come together in the same way, each on its own card.

public enum ArtifactRows {
    public static func isArtifact(_ item: TurnItem) -> Bool {
        item.kind.type == "html_visual" && item.kind.artifact != nil
    }

    private static func isCard(_ item: TurnItem) -> Bool { isArtifact(item) || item.kind.type == "media" }

    /// `breaks`: an item that ends a group (a reply, a message, a card of its own), as the timeline
    /// of each app sees it. Everything else between two artifacts is work.
    public static func arranged(_ items: [TurnItem], breaks: (TurnItem) -> Bool) -> [TurnItem] {
        guard items.lazy.filter(isCard).prefix(2).count == 2 else { return items }
        var out: [TurnItem] = []
        out.reserveCapacity(items.count)
        var group: [TurnItem] = []
        var after: [TurnItem] = []
        func close() {
            out += group + after
            group = []
            after = []
        }
        for item in items {
            if isCard(item) {
                out += after
                after = []
                group.append(item)
            } else if breaks(item) {
                close()
                out.append(item)
            } else if group.isEmpty {
                out.append(item)
            } else {
                after.append(item)
            }
        }
        close()
        return out
    }

    /// The artifacts that follow each other from `start`.
    public static func group(in items: [TurnItem], from start: Int) -> [TurnItem] {
        Array(items[start...].prefix(while: isArtifact))
    }
}

/// How the cards of a group share the width.
enum ArtifactGroupLayout {
    enum Size: Equatable { case large, half, wide }

    /// Rows of cards: the first is large, the next ones go two by two, and one left alone takes the
    /// width at the height of a small card. With an accessibility text size nothing is side by side.
    static func rows(_ count: Int, stacked: Bool) -> [[(index: Int, size: Size)]] {
        guard count > 0 else { return [] }
        var rows: [[(Int, Size)]] = [[(0, .large)]]
        var i = 1
        while i < count {
            if !stacked, i + 1 < count {
                rows.append([(i, .half), (i + 1, .half)])
                i += 2
            } else {
                rows.append([(i, .wide)])
                i += 1
            }
        }
        return rows
    }
}
