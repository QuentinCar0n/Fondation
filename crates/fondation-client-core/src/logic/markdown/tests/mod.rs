//! The cases of the Swift tests (`Markdown*Tests.swift`, `MathTextTests.swift`), then cases written
//! from the Swift code for the rules without one.

mod blocks;
mod inline;
mod math;
mod media;
mod speed;
mod tools;

use super::document::*;
use super::parser::{Block, parse};

fn strings(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

fn paragraph(s: &str) -> Block {
    Block::Paragraph(s.into())
}
