//! Keyboard shortcuts of the Windows app: the commands and their default keys, the saved list, the
//! `when` clauses, and the rows of Settings > Keybindings. Ported from `KeybindingCatalog`
//! (`SettingsPrefs.swift`), `ShellCommands.swift`, `KeybindingExtras.swift` and
//! `SettingsKeybindings.swift` of the Mac app.
//!
//! A shortcut is written `ctrl+alt+shift+key`. `cmd` is read as `ctrl`: a list saved by a Mac works.

mod catalog;
mod rows;
mod saved;
mod when;

pub use catalog::*;
pub use rows::*;
pub use saved::*;
pub use when::*;
