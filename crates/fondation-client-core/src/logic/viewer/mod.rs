//! What the live views share (remote desktop, device screen, server browser): plane geometry, and
//! the driver that runs one view's rules on a socket of the daemon.
//!
//! The rules of a view are a [`Viewer`]: a state machine without clock or socket, tested alone.
//! [`Link`] feeds it, keeps its timer and does what it asks. Drawing and decoding stay in the app.

mod link;

pub(crate) use link::{Effect, Input, Link, Viewer};

/// A point, in the unit the caller says.
#[derive(Debug, Clone, Copy, Default, PartialEq, uniffi::Record)]
pub struct ViewPoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, uniffi::Record)]
pub struct ViewSize {
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, uniffi::Record)]
pub struct ViewRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl ViewPoint {
    pub(crate) fn new(x: f64, y: f64) -> Self {
        ViewPoint { x, y }
    }

    /// Both axes between 0 and 1.
    pub(crate) fn unit(self) -> Self {
        ViewPoint::new(unit(self.x), unit(self.y))
    }

    pub(crate) fn distance(self, other: ViewPoint) -> f64 {
        let (dx, dy) = (self.x - other.x, self.y - other.y);
        (dx * dx + dy * dy).sqrt()
    }
}

impl ViewSize {
    pub(crate) fn new(width: f64, height: f64) -> Self {
        ViewSize { width, height }
    }

    pub(crate) fn is_empty(self) -> bool {
        self.width <= 0.0 || self.height <= 0.0
    }
}

/// `min(max(v, low), high)` of Swift: no panic on a NaN or on crossed bounds.
pub(crate) fn clamp(v: f64, low: f64, high: f64) -> f64 {
    v.max(low).min(high)
}

pub(crate) fn unit(v: f64) -> f64 {
    clamp(v, 0.0, 1.0)
}

/// A number as `JSONSerialization` writes it: a whole value has no fraction.
pub(crate) fn json_number(v: f64) -> serde_json::Value {
    if v.fract() == 0.0 && v.abs() < 9.0e15 {
        (v as i64).into()
    } else {
        v.into()
    }
}
