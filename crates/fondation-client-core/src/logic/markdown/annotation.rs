//! Strokes drawn on an image (`ExpandedMediaView.swift`), in coordinates from 0 to 1 of the image.

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum AnnotationTool {
    Draw,
    Arrow,
    Text,
    Erase,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum AnnotationColor {
    Red,
    Orange,
    Green,
    Black,
    White,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct AnnotationPoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AnnotationStroke {
    pub tool: AnnotationTool,
    pub color: AnnotationColor,
    pub points: Vec<AnnotationPoint>,
    pub text: String,
}

/// A shape to draw at the size of the image.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum AnnotationShape {
    /// Lines through points, round caps and joins.
    Lines {
        color: AnnotationColor,
        width: f64,
        paths: Vec<Vec<AnnotationPoint>>,
    },
    /// One line of semibold text centered on a point.
    Label {
        color: AnnotationColor,
        size: f64,
        center: AnnotationPoint,
        text: String,
        accessibility_label: String,
    },
}

/// The stroke to erase: the nearest one under 24 points of the view.
#[uniffi::export]
pub fn annotation_nearest(
    strokes: Vec<AnnotationStroke>,
    at: AnnotationPoint,
    view_width: f64,
    view_height: f64,
) -> Option<u32> {
    let mut best: Option<(usize, f64)> = None;
    for (i, stroke) in strokes.iter().enumerate() {
        for p in &stroke.points {
            let d = f64::hypot((p.x - at.x) * view_width, (p.y - at.y) * view_height);
            if d < 24.0 && best.is_none_or(|(_, b)| d < b) {
                best = Some((i, d));
            }
        }
    }
    best.map(|(i, _)| i as u32)
}

/// `AnnotationLayer`: the strokes, then the texts, at the size of the image.
#[uniffi::export]
pub fn annotation_layer(
    strokes: Vec<AnnotationStroke>,
    width: f64,
    height: f64,
) -> Vec<AnnotationShape> {
    let side = width.min(height);
    let line = (side / 160.0).max(2.0);
    let scale = |p: &AnnotationPoint| AnnotationPoint {
        x: p.x * width,
        y: p.y * height,
    };
    let mut shapes = Vec::new();
    for s in strokes.iter().filter(|s| s.tool != AnnotationTool::Text) {
        let points: Vec<AnnotationPoint> = s.points.iter().map(scale).collect();
        if points.is_empty() {
            continue;
        }
        let mut paths = vec![points.clone()];
        if let (AnnotationTool::Arrow, [start, end]) = (s.tool, points.as_slice()) {
            let angle = (end.y - start.y).atan2(end.x - start.x);
            for turn in [0.83, -0.83] {
                let a = angle + turn * std::f64::consts::PI;
                let tip = AnnotationPoint {
                    x: end.x + line * 5.0 * a.cos(),
                    y: end.y + line * 5.0 * a.sin(),
                };
                paths.push(vec![*end, tip]);
            }
        }
        shapes.push(AnnotationShape::Lines {
            color: s.color,
            width: line,
            paths,
        });
    }
    for s in strokes.iter().filter(|s| s.tool == AnnotationTool::Text) {
        shapes.push(AnnotationShape::Label {
            color: s.color,
            size: (side / 24.0).max(12.0),
            center: s
                .points
                .first()
                .map_or(AnnotationPoint { x: 0.0, y: 0.0 }, scale),
            accessibility_label: format!("Text label {}", s.text),
            text: s.text.clone(),
        });
    }
    shapes
}
