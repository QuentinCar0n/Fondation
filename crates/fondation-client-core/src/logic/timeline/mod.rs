//! The timeline of a thread (`TimelineBlock`, `SharedViews.swift`, `Timeline*.swift`,
//! `ThreadStatusLine.swift`): grouping, cards, texts, folds, gaps, minimap and scroll memory.
//! [`TimelineModel`] is the way in.

mod agents;
mod blocks;
mod cards;
mod failure;
mod filter;
mod folds;
mod handoff;
mod item;
mod machines;
mod message;
mod minimap;
mod model;
mod output;
mod page;
mod plans;
mod scroll;
mod status;
mod tools;
mod working;

pub use agents::*;
pub use blocks::{TimelineLayout, TimelineTheme, TimelineWorkStats, timeline_worked_label};
pub use cards::*;
pub use failure::*;
pub use filter::{
    TimelineStreaming, TimelineToolCalls, timeline_streaming, timeline_streaming_text,
    timeline_tool_calls,
};
pub use folds::*;
pub use handoff::*;
pub use item::TimelineAsset;
pub(crate) use item::{Item, Thread, Type};
pub use machines::*;
pub use message::*;
pub use minimap::*;
pub use model::*;
pub(crate) use model::{FeedItem, FeedThread};
pub use output::*;
pub use page::*;
pub use plans::{PlanPlace, PlanStep, PlanStepState, TimelinePlan};
pub use scroll::*;
pub use status::{ThreadStatusKind, ThreadStatusLine};
pub use working::*;

#[cfg(test)]
mod tests;
