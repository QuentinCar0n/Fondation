//! Where the video is on the screen, with the local zoom (`DesktopViewport`).

use crate::logic::viewer::{ViewPoint, ViewRect, ViewSize, clamp, unit};

pub(crate) const MAX_ZOOM: f64 = 6.0;
const FOLLOW_MARGIN: f64 = 40.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct Viewport {
    pub container: ViewSize,
    pub video: ViewSize,
    pub zoom: f64,
    /// Shift of the center of the video.
    pub pan: ViewPoint,
}

impl Viewport {
    pub fn new(container: ViewSize, video: ViewSize) -> Self {
        Viewport {
            container,
            video,
            zoom: 1.0,
            pan: ViewPoint::default(),
        }
    }

    /// Size of the video fitted in the container, without zoom.
    fn fit(&self) -> ViewSize {
        if self.video.is_empty() || self.container.is_empty() {
            return self.container;
        }
        let s = (self.container.width / self.video.width)
            .min(self.container.height / self.video.height);
        ViewSize::new(self.video.width * s, self.video.height * s)
    }

    pub fn rect(&self) -> ViewRect {
        let f = self.fit();
        let (width, height) = (f.width * self.zoom, f.height * self.zoom);
        ViewRect {
            x: self.container.width / 2.0 + self.pan.x - width / 2.0,
            y: self.container.height / 2.0 + self.pan.y - height / 2.0,
            width,
            height,
        }
    }

    /// A point of the view as a fraction of the video.
    pub fn normalize(&self, p: ViewPoint) -> ViewPoint {
        let r = self.rect();
        if r.width <= 0.0 || r.height <= 0.0 {
            return ViewPoint::new(0.5, 0.5);
        }
        ViewPoint::new(unit((p.x - r.x) / r.width), unit((p.y - r.y) / r.height))
    }

    /// Relative zoom: the point `a` of the view stays under the fingers.
    pub fn zoom_by(&mut self, scale: f64, a: ViewPoint) {
        let r = self.rect();
        if r.width <= 0.0 || r.height <= 0.0 || !scale.is_finite() || scale <= 0.0 {
            return;
        }
        let z = clamp(self.zoom * scale, 1.0, MAX_ZOOM);
        let (u, v) = ((a.x - r.x) / r.width, (a.y - r.y) / r.height);
        let f = self.fit();
        let (w, h) = (f.width * z, f.height * z);
        self.zoom = z;
        self.pan = ViewPoint::new(
            a.x - u * w + w / 2.0 - self.container.width / 2.0,
            a.y - v * h + h / 2.0 - self.container.height / 2.0,
        );
        self.clamp();
    }

    pub fn pan_by(&mut self, dx: f64, dy: f64) {
        self.pan.x += dx;
        self.pan.y += dy;
        self.clamp();
    }

    /// Keeps a fraction of the video in sight while zoomed.
    pub fn follow(&mut self, n: ViewPoint) {
        if self.zoom <= 1.0 {
            return;
        }
        let r = self.rect();
        let shift = |p: f64, side: f64| {
            if p < FOLLOW_MARGIN {
                FOLLOW_MARGIN - p
            } else if p > side - FOLLOW_MARGIN {
                side - FOLLOW_MARGIN - p
            } else {
                0.0
            }
        };
        let dx = shift(r.x + n.x * r.width, self.container.width);
        let dy = shift(r.y + n.y * r.height, self.container.height);
        if dx != 0.0 || dy != 0.0 {
            self.pan_by(dx, dy);
        }
    }

    /// No empty band when the video is larger than the view; centered when it fits.
    pub fn clamp(&mut self) {
        if self.zoom <= 1.0 {
            self.pan = ViewPoint::default();
            return;
        }
        let f = self.fit();
        let mx = ((f.width * self.zoom - self.container.width) / 2.0).max(0.0);
        let my = ((f.height * self.zoom - self.container.height) / 2.0).max(0.0);
        self.pan = ViewPoint::new(clamp(self.pan.x, -mx, mx), clamp(self.pan.y, -my, my));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(x: f64, y: f64) -> ViewPoint {
        ViewPoint::new(x, y)
    }
    fn viewport(w: f64, h: f64) -> Viewport {
        Viewport::new(ViewSize::new(w, h), ViewSize::new(1600.0, 1000.0))
    }

    #[test]
    fn aspect_fit_and_normalize() {
        let vp = viewport(400.0, 400.0);
        assert_eq!(
            vp.rect(),
            ViewRect {
                x: 0.0,
                y: 75.0,
                width: 400.0,
                height: 250.0
            }
        );
        assert_eq!(vp.normalize(p(200.0, 200.0)), p(0.5, 0.5));
        assert_eq!(vp.normalize(p(-10.0, 0.0)), p(0.0, 0.0));
        let empty = Viewport::new(ViewSize::default(), ViewSize::default());
        assert_eq!(empty.normalize(p(3.0, 3.0)), p(0.5, 0.5));
    }

    #[test]
    fn zoom_keeps_the_anchor_under_the_fingers() {
        let mut vp = viewport(400.0, 250.0);
        let anchor = p(300.0, 100.0);
        let before = vp.normalize(anchor);
        vp.zoom_by(2.0, anchor);
        assert_eq!(vp.zoom, 2.0);
        assert!(vp.normalize(anchor).distance(before) < 1e-9);
        vp.zoom_by(0.1, anchor);
        assert_eq!((vp.zoom, vp.pan), (1.0, p(0.0, 0.0)));
        vp.zoom_by(f64::NAN, anchor);
        vp.zoom_by(-1.0, anchor);
        assert_eq!(vp.zoom, 1.0);
        vp.zoom_by(100.0, anchor);
        assert_eq!(vp.zoom, MAX_ZOOM);
    }

    #[test]
    fn pan_is_clamped_to_the_video() {
        let mut vp = viewport(400.0, 250.0);
        vp.zoom = 2.0;
        vp.pan_by(10_000.0, -10_000.0);
        assert_eq!(vp.pan, p(200.0, -125.0));
        assert_eq!(vp.rect().x, 0.0);
    }

    /// Written from `follow`.
    #[test]
    fn the_pointer_stays_forty_points_inside() {
        let mut vp = viewport(400.0, 250.0);
        vp.follow(p(0.0, 0.0));
        assert_eq!(vp.pan, p(0.0, 0.0));
        vp.zoom = 2.0;
        // The fraction 0.9 is at x = 0.9 * 800 - 200 = 520: 160 too far.
        vp.follow(p(0.9, 0.5));
        assert_eq!(vp.pan, p(-160.0, 0.0));
        // The edge of the video stops the shift.
        vp.follow(p(1.0, 0.5));
        assert_eq!(vp.pan, p(-200.0, 0.0));
    }
}
