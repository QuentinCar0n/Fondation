//! Fonts of a reply from the settings of Appearance (`MobilePref.textStyle`).

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownFontDesign {
    System,
    Rounded,
    Serif,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MarkdownTextStyle {
    pub design: MarkdownFontDesign,
    /// Name of the monospace font, none for the one of the system.
    pub mono_name: Option<String>,
    /// Size of the code blocks, none to follow the text.
    pub code_size: Option<f64>,
    pub render_math: bool,
}

/// Style for the stored Font, Monospace font, Code font size (8 to 20) and Render math. An unknown
/// font is the system one. The Mac reads its own settings (`text/fonts.rs`).
#[uniffi::export]
pub fn markdown_text_style(
    font: String,
    mono_font: String,
    code_custom_size: bool,
    code_font_size: f64,
    render_math: bool,
) -> MarkdownTextStyle {
    MarkdownTextStyle {
        design: match font.as_str() {
            "rounded" => MarkdownFontDesign::Rounded,
            "serif" => MarkdownFontDesign::Serif,
            _ => MarkdownFontDesign::System,
        },
        mono_name: (mono_font == "menlo").then(|| "Menlo".into()),
        code_size: code_custom_size.then(|| code_font_size.clamp(8.0, 20.0)),
        render_math,
    }
}
