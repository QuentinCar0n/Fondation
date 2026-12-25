import SwiftUI
import Vision
import XCTest
@testable import FondationKit
@testable import FondationMobile

/// At the largest text size the words of these rows are read whole, on the width of an iPhone (#21).
/// The words are read from the drawing. Some are as long as they get in French.
@MainActor
final class LargeTextIsWholeTests: XCTestCase {
    /// The usual size, the last one before the accessibility sizes, the first of those and the largest one.
    private static let sizes: [DynamicTypeSize] = [.large, .xxxLarge, .accessibility1, .accessibility5]
    /// A row of the chat, and the inside of the card of Health.
    private static let row: CGFloat = 370
    private static let card: CGFloat = 338

    private func lines(_ view: some View, width: CGFloat, _ size: DynamicTypeSize, accurate: Bool) throws -> [String] {
        let renderer = ImageRenderer(content: view.frame(width: width).padding(16).background(Color.white)
            .environment(\.colorScheme, .light).environment(\.dynamicTypeSize, size))
        renderer.scale = 3
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        // A corrected reading would complete a word that is cut.
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(renderer.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    private static func letters(_ text: String) -> String {
        String(text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber })
    }

    /// `words` are whole: each on one line, or `wrapping` where a long one may go over two. Nothing is cut.
    private func check(_ view: some View, reads words: [String], wrapping: Bool = false, width: CGFloat, sizes: [DynamicTypeSize] = LargeTextIsWholeTests.sizes,
                       _ name: String, line: UInt = #line) throws {
        for size in sizes {
            var read: [String] = []
            // The fast reading takes a moment, the other one seconds: only for what the first did not find.
            let found = try [false, true].contains { accurate in
                read = try lines(view, width: width, size, accurate: accurate)
                let places = wrapping ? [Self.letters(read.joined())] : read.map(Self.letters)
                return !read.contains { $0.contains("...") || $0.contains("…") } && words.allSatisfy { word in places.contains { $0.contains(Self.letters(word)) } }
            }
            XCTAssertTrue(found, "\(name) at \(size) reads \(read)", line: line)
        }
    }

    func testAllAndNoneOfHealthStayInOnePiece() throws {
        let header = HealthAccessHeader(allowed: 0, total: 14, onAll: {}, onNone: {})
        try check(header, reads: ["None", "All"], width: Self.card, "the header")
        for size in Self.sizes {
            let read = try lines(header, width: Self.card, size, accurate: true)
            XCTAssertFalse(read.contains { $0.contains("AllNone") }, "the two buttons are one word at \(size): \(read)")
        }
        for section in HealthSection.allCases where section.metrics.count > 1 {
            try check(HealthGroupHeader(section: section, allOn: true) {}, reads: ["None"], width: Self.card, section.title)
        }
    }

    func testTheNamesOfTheCategoriesOfHealthAreWhole() throws {
        for metric in HealthMetric.allCases {
            let tile = Toggle(metric.title, isOn: .constant(true)).toggleStyle(HealthCategoryTileStyle(metric: metric))
            try check(tile, reads: [metric.title], wrapping: true, width: Self.card, metric.title)
        }
    }

    private func notice(_ title: String, _ body: String) -> NoticeRecord {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        return NoticeRecord(key: title, occurrence: nil, category: .approval, priority: .high, title: title, body: body,
                            threadId: "t", projectId: nil, firstAt: day, lastAt: day)
    }

    func testThePillOfAWaitingRequestIsWhole() throws {
        for title in ["Approval needed", "Approbation requise"] {
            try check(NoticeBanner(record: notice(title, "Notes"), onOpen: {}, onClose: {}),
                      reads: title.components(separatedBy: " ") + ["Notes", "Open"], width: Self.row, title)
        }
    }

    func testTheSameRequestIsWholeInTheListOfNotices() throws {
        try check(NoticeHistoryRow(record: notice("Approbation requise", "Notes")), reads: ["Approbation", "requise", "Notes"],
                  width: Self.row, "the row")
    }

    func testTheHeaderOfTheWorkIsWholeBesideTheAgents() throws {
        let kinds: [[String: Any]] = [
            ["type": "command_execution", "command": "ls", "exit_code": 0], ["type": "command_execution", "command": "false", "exit_code": 1],
        ]
        let items = try kinds.enumerated().map { i, kind in
            try JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: [
                "id": "c\(i)", "thread_id": "t", "run_id": "r1", "ordinal": i, "created_at_ms": 0, "updated_at_ms": 0, "kind": kind,
            ]))
        }
        let store = try XCTUnwrap(UserDefaults(suiteName: "LargeTextIsWholeTests"))
        defer { store.removePersistentDomain(forName: "LargeTextIsWholeTests") }
        for (mode, words) in [(UIMode.advanced, ["Worked", "for"]), (.simple, ["Ran", "commands", "failed"])] {
            store.set(mode.rawValue, forKey: UIMode.defaultsKey)
            for agents in ["8 agents", "8 collaborateurs"] {
                // Twice: a list gives each row less height than it asks for.
                let rows = VStack { ForEach(0..<2, id: \.self) { _ in
                    WorkedForRow(items: items, durationMs: 252_000, running: false, render: { _ in AnyView(EmptyView()) },
                                 trailing: AnyView(MobileThreadBAgentsLabel(text: agents)))
                } }.defaultAppStorage(store)
                try check(rows, reads: words + agents.components(separatedBy: " "), width: Self.row, sizes: [.large, .accessibility1, .accessibility5], "\(mode), \(agents)")
            }
        }
    }
}
