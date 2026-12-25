import FondationKit
import SwiftUI

/// A line of the terminal, as wide as its characters.
struct MobileTerminalLine: View {
    let text: AttributedString
    let fontSize: Double

    var body: some View {
        Text(text)
            .textFont(fontSize, design: .monospaced)
            .foregroundStyle(Color(white: 0.92))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// The room of the terminal on the screen, and how many rows and columns fit in it. The count follows the
/// room (rotation, keyboard) and the size of a character as it is drawn: the text size of the person, the
/// monospace font of Settings, the size chosen in the terminal (#21).
struct MobileTerminalRoom<Content: View>: View {
    let fontSize: Double
    let onFit: (TerminalGrid) -> Void
    @ViewBuilder let content: Content
    @State private var cell: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            content
                .background(alignment: .topLeading) { ruler }
                .onChange(of: MobileTerminalMetrics.grid(room: geo.size, cell: cell), initial: true) { _, grid in
                    if let grid { onFit(grid) }
                }
        }
    }

    /// Never seen: a line of the terminal, measured.
    private var ruler: some View {
        let count = 20
        return MobileTerminalLine(text: AttributedString(String(repeating: "M", count: count)), fontSize: fontSize)
            .onGeometryChange(for: CGSize.self) { CGSize(width: $0.size.width / CGFloat(count), height: $0.size.height) } action: { cell = $0 }
            .hidden()
            .accessibilityHidden(true)
    }
}

enum MobileTerminalMetrics {
    static let sides: CGFloat = 8
    static let ends: CGFloat = 6
    /// The mark that the list scrolls to, under the last line.
    static let mark: CGFloat = 1

    /// Rows and columns that fit whole, nil while a size is not known yet.
    static func grid(room: CGSize, cell: CGSize) -> TerminalGrid? {
        guard room.width > 40, room.height > 40, cell.width > 0, cell.height > 0 else { return nil }
        // Half a pixel of rounding must not take a row away.
        let cols = Int((room.width - 2 * sides + 0.1) / cell.width)
        let rows = Int((room.height - 2 * ends - mark + 0.1) / cell.height)
        // Under this a shell is of no use: the page then scrolls.
        return TerminalGrid(cols: UInt16(min(max(cols, 10), 300)), rows: UInt16(min(max(rows, 4), 200)))
    }
}
