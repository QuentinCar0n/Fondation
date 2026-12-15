import Testing
@testable import FondationKit

@MainActor
struct MarkdownTableTests {
    @Test func parsesColumnAlignment() {
        let md = """
        | A | B | C | D |
        |:--|:-:|--:|---|
        | 1 | 2 | 3 | 4 |
        """
        guard case let .table(header, rows, aligns) = MarkdownView.parse(md).first else {
            Issue.record("no table"); return
        }
        #expect(header == ["A", "B", "C", "D"])
        #expect(rows == [["1", "2", "3", "4"]])
        #expect(aligns == [.leading, .center, .trailing, .none])
        #expect(MarkdownView.tableMarkdown(header: header, rows: rows, aligns: aligns).contains("| :--- | :---: | ---: | --- |"))
    }

    @Test func detectsNumericAndCodeColumns() {
        let rows = [["`tools/g2g`", "12,480", "18.2 ms", "Glass to glass"], ["`x`", "9,902", "0.4%", "short"]]
        #expect(MarkdownTableColumns.numeric(rows: rows, column: 1))
        #expect(MarkdownTableColumns.numeric(rows: rows, column: 2))
        #expect(!MarkdownTableColumns.numeric(rows: rows, column: 3))
        #expect(!MarkdownTableColumns.compressible(rows: rows, column: 0))
        #expect(MarkdownTableColumns.compressible(rows: rows, column: 3))
        #expect(MarkdownTableColumns.effective([], rows: rows, column: 1) == .trailing)
        #expect(MarkdownTableColumns.effective([.center], rows: rows, column: 0) == .center)
    }

    @Test func shrinksWidestTextColumnFirst() {
        let layout = MarkdownTableLayout(columns: 3, rows: 2, compressible: [false, true, true], aligns: [])
        let cache = MarkdownTableLayout.Cache(natural: [150, 500, 200], minimum: [150, 140, 140], comfortable: [150, 260, 200])
        #expect(layout.widths(1000, cache) == [150, 500, 200])
        let w = layout.widths(600, cache)
        #expect(w[0] == 150)
        #expect(w[2] == 200)
        #expect(w[1] <= 250 && w[1] >= 248)
        #expect(layout.widths(300, cache) == [150, 140, 140])
        #expect(layout.widths(nil, cache) == [150, 140, 140])
    }

    @Test func tsvFlattensTabsAndNewlines() {
        #expect(MarkdownView.tableTSV(header: ["a", "b"], rows: [["x\ty", "z"]]) == "a\tb\nx y\tz")
    }
}
