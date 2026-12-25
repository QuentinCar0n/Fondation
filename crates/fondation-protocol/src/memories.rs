//! The central memory (#15) on the wire.

use serde::{Deserialize, Serialize};

/// Live event: how many memories agents read, and how many wait for the person. Never a text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct MemoryCounts {
    pub active: u32,
    pub pending: u32,
}
