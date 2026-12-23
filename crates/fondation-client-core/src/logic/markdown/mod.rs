//! Markdown of the replies (`Markdown*.swift`, `MathText.swift`), and the syntax colors of the file
//! viewers.

mod annotation;
mod document;
mod highlight;
mod incremental;
mod inline;
mod keywords;
mod large;
mod links;
mod math;
mod math_tables;
mod media;
mod mermaid;
mod parser;
mod punctuation;
mod selection;
mod style;
mod table;
mod template;

pub use annotation::*;
pub use document::*;
pub use highlight::*;
pub use large::MarkdownLargePreview;
pub use links::*;
pub use media::*;
pub use mermaid::*;
pub use selection::*;
pub use style::*;
pub use table::*;
pub use template::*;

#[cfg(test)]
mod tests;
