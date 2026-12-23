//! FILES: the files panel, the previews, what goes into a message as an attachment, the icon of a
//! project. Everything that reads a whole file is meant for a background thread.

mod archives;
mod documents;
mod icon_choice;
mod icons;
mod intake;
mod media;
mod previewers;
mod source;
mod sqlite;
mod tree;
mod xml;

pub use archives::*;
pub use documents::*;
pub use icon_choice::*;
pub use icons::*;
pub use intake::*;
pub use media::*;
pub use previewers::*;
pub use source::*;
pub use sqlite::*;
pub use tree::*;

#[cfg(test)]
mod tests;
