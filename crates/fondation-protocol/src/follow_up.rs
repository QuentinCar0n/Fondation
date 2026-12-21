//! Follow-up messages: a message sent while a turn runs is either queued (it starts its own turn
//! after this one) or steered (the running agent reads it now). `follow_up_mode` in the server
//! settings says who picks, shared by the Mac and the iPhone (#11).

use serde::{Deserialize, Serialize};

/// `follow_up_mode`: how a message sent during a running turn is routed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FollowUpSetting {
    /// The daemon decides from fixed rules; when unsure the message is queued.
    #[default]
    Auto,
    /// The app lets the user choose on each send (iPhone menu, Mac setting plus Cmd+Enter).
    Ask,
    /// Every follow-up waits for its own turn.
    Queue,
    /// Every follow-up is read by the running agent when it can be.
    Steer,
}
