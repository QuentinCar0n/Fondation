//! Logic of the Apple package `FondationKit` that is not UI, ported once for Android and Windows.
//! Pure functions: input records in, output records out. Clock, locale and files are passed in.
//! Text offsets that cross the FFI are UTF-16 units.

pub mod charts;
pub mod citations;
pub mod diff;
pub mod error;
pub(crate) mod percent;
#[allow(dead_code)] // used by the markdown port
pub(crate) mod swift_text;
