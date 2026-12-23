//! The diff panel (`SurfaceViews.swift`, `DiffInspectorView`): which files show, the file tree, the
//! rows of a file, and the texts of its comments.

mod comments;
mod files;
mod rows;

pub use comments::*;
pub use files::*;
pub use rows::*;

#[cfg(test)]
mod tests;
