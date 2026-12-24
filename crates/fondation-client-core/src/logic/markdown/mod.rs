//! Markdown of the replies (`Markdown*.swift`, `MathText.swift`). The syntax colors of the file viewers
//! are in `text/highlight.rs`; the code blocks of a reply have none.

mod annotation;
mod document;
mod incremental;
mod inline;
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
pub use large::MarkdownLargePreview;
pub(crate) use large::file_size;
pub use links::*;
pub(crate) use links::{url_host, written_host};
pub use media::*;
pub use mermaid::*;
pub use selection::*;
pub use style::*;
pub use table::*;
pub use template::*;

#[cfg(test)]
mod tests;
