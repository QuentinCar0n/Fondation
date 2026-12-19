//! Settings > Sharing & access > "Approve new devices".

use serde::{Deserialize, Serialize};

/// Settings > Sharing & access > "Approve new devices": who must be approved on the Mac, with
/// the 4-digit code both screens show, before a pairing link gives a device its token.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeviceApproval {
    /// No approval: the link alone pairs.
    Never,
    /// Only a device outside the local network (Internet, Tailscale, a relay).
    OutsideLocalNetwork,
    /// Every new device (default, and any value this daemon does not know).
    #[default]
    #[serde(other)]
    Always,
}

impl DeviceApproval {
    /// True when a device must be approved, given whether it connects from the local network.
    pub fn required(self, from_local_network: bool) -> bool {
        match self {
            Self::Always => true,
            Self::OutsideLocalNetwork => !from_local_network,
            Self::Never => false,
        }
    }
}
