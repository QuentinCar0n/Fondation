use super::super::math::{inline_markdown, render};
use super::*;

#[test]
fn scripts_greek_and_relations() {
    assert_eq!(render("x^2 + y^2 = z^2"), "x² + y² = z²");
    assert_eq!(render(r"\alpha \leq \beta"), "α ≤ β");
    assert_eq!(render("e^{-x}"), "e⁻ˣ");
    assert_eq!(render(r"\sum_{i=1}^{n} i"), "∑ᵢ₌₁ⁿ i");
    assert_eq!(render(r"\mathbb{R}^n"), "ℝⁿ");
    // No superscript for pi: the exponent stays readable.
    assert_eq!(render(r"e^{i\pi} + 1 = 0"), "e^(iπ) + 1 = 0");
}

#[test]
fn fractions_roots_and_text() {
    assert_eq!(render(r"\frac{a+b}{2}"), "(a+b)/2");
    assert_eq!(render(r"\frac{1}{2}"), "½");
    assert_eq!(render(r"\frac{3}{7}"), "³⁄₇");
    assert_eq!(render(r"\sqrt{x+1}"), "√(x+1)");
    assert_eq!(render(r"\sqrt[3]{x}"), "³√x");
    assert_eq!(render(r"\text{if } x > 0"), "if x > 0");
    assert_eq!(render(r"\left( \frac{a}{b} \right)"), "( a/b )");
    assert_eq!(render(r"\vec{v}"), "v\u{20D7}");
    assert_eq!(render(r"\unknowncommand x"), "unknowncommand x");
}

#[test]
fn rows_accents_and_escapes() {
    assert_eq!(
        render(r"\begin{array}{cc} a & b \\ c & d \end{array}"),
        "a b \n c d"
    );
    assert_eq!(render(r"\hat{ab} \not= x'"), "a\u{302}b\u{302} =\u{338} x′");
    assert_eq!(
        render(r"\binom{n}{k} \{x\} \| a\,b"),
        "(n choose k) {x} ‖ a b"
    );
    assert_eq!(render(r"\left. x \right|"), "x |");
    assert_eq!(render(r"x^* y_{*} z^{}"), "x∗ y∗ z");
    assert_eq!(render(r"\text{50\% {a}}"), "50% {a}");
    assert_eq!(render(r"x^q"), "x^q");
}

#[test]
fn deep_groups_do_not_overflow() {
    let deep = format!("{}x", "{".repeat(100_000));
    assert_eq!(render(&deep), "x");
    render(&r"\sqrt".repeat(100_000));
    render(&"^".repeat(100_000));
}

#[test]
fn inline_math_in_markdown() {
    assert_eq!(
        inline_markdown(r"Area is $\pi r^2$ here."),
        "Area is *π r²* here."
    );
    assert_eq!(inline_markdown(r"So \(a \neq b\)."), "So *a ≠ b*.");
    assert_eq!(
        inline_markdown("It costs $5 and $10."),
        "It costs $5 and $10."
    );
    assert_eq!(
        inline_markdown("Run $deploy then $test now"),
        "Run $deploy then $test now"
    );
    assert_eq!(
        inline_markdown("Use `$x^2$` literally"),
        "Use `$x^2$` literally"
    );
    assert_eq!(inline_markdown("$a_{bc}$"), r"*a\_(bc)*");
    assert_eq!(inline_markdown(r"\$a$ and `$b$"), r"\$a$ and `*b*");
    assert_eq!(inline_markdown("$$a$ $a $b$2"), "$$a$ $a $b$2");
    let long = format!("${}$", "a".repeat(302));
    assert_eq!(inline_markdown(&long), long);
}

#[test]
fn display_math_blocks_with_either_delimiter() {
    let math = |s: &str| [Block::Math(s.into())];
    assert_eq!(parse("$$x^2$$"), math("x^2"));
    assert_eq!(parse("\\[\nx^2\n\\]"), math("x^2"));
    assert_eq!(parse("\\[ a = b \\]"), math("a = b"));
    assert_eq!(parse("$$ a\nb $$"), math("a b"));
    assert_eq!(parse("$$\nopen"), math("open"));
}

#[test]
fn math_is_drawn_only_when_asked() {
    let shown = |render_math| {
        let options = MarkdownOptions {
            render_math,
            ..Default::default()
        };
        match markdown_document("$$x^2$$".into(), options)
            .blocks
            .remove(0)
        {
            MarkdownBlock::Math { shown, source } => (shown, source),
            b => panic!("{b:?}"),
        }
    };
    assert_eq!(shown(true), ("x²".into(), "x^2".into()));
    assert_eq!(shown(false).0, "x^2");
}

#[test]
fn text_style_from_stored_settings() {
    use super::super::style::*;
    let s = markdown_text_style("rounded".into(), "menlo".into(), true, 40.0, true);
    assert_eq!(s.design, MarkdownFontDesign::Rounded);
    assert_eq!(s.mono_name.as_deref(), Some("Menlo"));
    assert_eq!(s.code_size, Some(20.0));
    assert!(s.render_math);
    let d = markdown_text_style("dm-sans".into(), "system".into(), false, 12.0, false);
    assert_eq!(d.design, MarkdownFontDesign::System);
    assert_eq!(
        (d.mono_name, d.code_size, d.render_math),
        (None, None, false)
    );
}
