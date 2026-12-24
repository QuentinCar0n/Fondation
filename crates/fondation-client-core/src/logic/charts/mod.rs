//! Arithmetic of the data visuals (`DataVisuals/*.swift`): colors, deltas, value texts, dials,
//! rings, sparklines and trends.

mod palette;
mod shapes;
mod trend;
pub(crate) mod values;

pub use palette::*;
pub use shapes::*;
pub use trend::*;
pub use values::*;

#[cfg(test)]
mod tests;
