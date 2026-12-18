import Testing
@testable import FondationKit

@Suite struct MathTextTests {
    @Test func scriptsGreekAndRelations() {
        #expect(MathText.render("x^2 + y^2 = z^2") == "x² + y² = z²")
        #expect(MathText.render(#"\alpha \leq \beta"#) == "α ≤ β")
        #expect(MathText.render(#"e^{-x}"#) == "e⁻ˣ")
        #expect(MathText.render(#"\sum_{i=1}^{n} i"#) == "∑ᵢ₌₁ⁿ i")
        #expect(MathText.render(#"\mathbb{R}^n"#) == "ℝⁿ")
        // No Unicode superscript for π: the exponent stays readable.
        #expect(MathText.render(#"e^{i\pi} + 1 = 0"#) == "e^(iπ) + 1 = 0")
    }

    @Test func fractionsRootsAndText() {
        #expect(MathText.render(#"\frac{a+b}{2}"#) == "(a+b)/2")
        #expect(MathText.render(#"\frac{1}{2}"#) == "½")
        #expect(MathText.render(#"\frac{3}{7}"#) == "³⁄₇")
        #expect(MathText.render(#"\sqrt{x+1}"#) == "√(x+1)")
        #expect(MathText.render(#"\sqrt[3]{x}"#) == "³√x")
        #expect(MathText.render(#"\text{if } x > 0"#) == "if x > 0")
        #expect(MathText.render(#"\left( \frac{a}{b} \right)"#) == "( a/b )")
        #expect(MathText.render(#"\vec{v}"#) == "v\u{20D7}")
        #expect(MathText.render(#"\unknowncommand x"#) == "unknowncommand x")
    }

    @Test func inlineMathInMarkdown() {
        #expect(MathText.inlineMarkdown("Area is $\\pi r^2$ here.") == "Area is *π r²* here.")
        #expect(MathText.inlineMarkdown(#"So \(a \neq b\)."#) == "So *a ≠ b*.")
        // Prices and skill references stay text.
        #expect(MathText.inlineMarkdown("It costs $5 and $10.") == "It costs $5 and $10.")
        #expect(MathText.inlineMarkdown("Run $deploy then $test now") == "Run $deploy then $test now")
        // Code spans are left alone.
        #expect(MathText.inlineMarkdown("Use `$x^2$` literally") == "Use `$x^2$` literally")
        // Markdown characters in the result are escaped.
        #expect(MathText.inlineMarkdown("$a_{bc}$") == "*a\\_(bc)*")
    }

    @Test func displayMathBlocksWithEitherDelimiter() {
        #expect(MarkdownView.parse("$$x^2$$") == [.math("x^2")])
        #expect(MarkdownView.parse("\\[\nx^2\n\\]") == [.math("x^2")])
        #expect(MarkdownView.parse("\\[ a = b \\]") == [.math("a = b")])
    }

    @Test func textStyleFromStoredSettings() {
        let s = MobilePref.textStyle(font: "rounded", monoFont: "menlo", codeCustomSize: true, codeFontSize: 40, renderMath: true)
        #expect(s.design == .rounded)
        #expect(s.monoName == "Menlo")
        #expect(s.codeSize == 20)
        #expect(s.renderMath)
        let d = MobilePref.textStyle(font: "dm-sans", monoFont: "system", codeCustomSize: false, codeFontSize: 12, renderMath: false)
        #expect(d == MarkdownTextStyle(design: .system, monoName: nil, codeSize: nil, renderMath: false))
    }
}
