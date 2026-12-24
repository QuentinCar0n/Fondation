//! The machine's own browser, seen and driven from here (`PreviewStream.swift`,
//! `PreviewStreamMobile.swift`): the stream `/api/preview-stream/ws`, who has control, gestures,
//! dialogs and files of the page, and the notices of a page that needs the user.

pub mod control;
pub mod interventions;
mod session;
pub mod stream;
pub mod tabs;
