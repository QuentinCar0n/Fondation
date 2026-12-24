import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// Every line of a file must come out whole, and in a finite time.
@Suite struct SourceSyntaxHighlighterTests {
    private static let palette = SourceSyntaxHighlighter.Palette(
        plain: .black, keyword: .red, string: .green, number: .blue, comment: .gray, type: .orange)

    @Test(.timeLimit(.minutes(1)), arguments: [
        "@State var x = 1", "#if DEBUG", "    @ViewBuilder let a: Int", "@", "#", "a @ b", "½ cup", "let n = ②",
        "let s = \"@State\" // @MainActor", "0xFF + 1_000",
    ])
    func aLineKeepsItsText(_ line: String) throws {
        let language = try #require(SourceSyntaxHighlighter.language(forPath: "a.swift"))
        let out = SourceSyntaxHighlighter.highlight(line, language: language, palette: Self.palette)
        #expect(String(out.characters) == line)
    }

    @Test(arguments: ["@State", "#if", "#available"])
    func aKeywordWithItsSignIsOneKeyword(_ word: String) throws {
        let language = try #require(SourceSyntaxHighlighter.language(forPath: "a.swift"))
        let out = SourceSyntaxHighlighter.highlight("\(word) x", language: language, palette: Self.palette)
        let first = try #require(out.runs.first)
        #expect(String(out[first.range].characters) == word)
        #expect(first.foregroundColor == .red)
    }
}
