//! Pure decision rules of the Jumpspace encoder pipeline, ported from the
//! Mac host's Swift (spec 2026-12-13-jumpspace-portable-encoder, phase 2).
//!
//! Every type here is plain data and logic: no clock, no I/O, no platform
//! API. Times are seconds as `f64` passed in by the caller, so a Windows or
//! Linux host, a test, or the Mac through UniFFI drive the same rules.
//!
//! | Module | Swift source | Rules |
//! | --- | --- | --- |
//! | [`stream`] | `StreamPolicy.swift` | keyframe coalescing, send backlog, encode time fallback, capture surfaces |
//! | [`governor`] | `FrameRateGovernor.swift` | sharpness budget, scale and frame rate ladder |
//! | [`admission`] | `FrameAdmission.swift` | predictive admission, frame rate arbiter, encoded size tally |
//! | [`refine`] | `RefinePolicy.swift` | refinement bursts and QP boost |
//! | [`knobs`] | `HEVCEncoder.swift` | QP boost, bitrate knob, LTR ack queue |
//! | [`dirty`] | `DirtyWeights.swift` | bitrate split between tiles |
//! | [`content`] | `ContentClassifier.swift`, `ContentPolicy.swift` | content kind and its stream settings |
//! | [`tuning`] | `UserDefaults` | settings by key |

pub mod admission;
pub mod content;
pub mod dirty;
pub mod geom;
pub mod governor;
pub mod knobs;
pub mod refine;
pub mod stream;
pub mod tuning;

pub use geom::Rect;
pub use tuning::Tuning;

/// Content class of a frame for predictive admission (spec section 1,
/// quality by content). Same cases as
/// `jumpspace_host_core::admission::ContentClass`; a host maps them one to
/// one (this crate has no dependency).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ContentClass {
    Still,
    Typing,
    Motion,
    Keyframe,
}

/// Opaque identity of a capture surface (Swift `ObjectIdentifier` of the
/// IOSurface). Any value unique among the live surfaces works; the policies
/// compare it only and never hold the surface.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct SurfaceId(pub u64);
