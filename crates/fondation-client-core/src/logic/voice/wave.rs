//! The sound wave of the composer (`DictationVoiceVisuals.swift`).

/// The quiet voices stay visible.
fn seen(level: f64) -> f64 {
    level.max(0.0).powf(0.7).min(1.0)
}

/// Heights of the bars from 0 to 1: the newest level on the right, the others go left. With 12
/// bars or less one level out of two is read. `levels`: `DictationView::levels`.
#[uniffi::export]
pub fn dictation_bars(levels: Vec<f32>, bars: u32) -> Vec<f64> {
    let bars = bars as usize;
    let step = if bars > 12 { 1 } else { 2 };
    (0..bars)
        .map(|i| {
            let back = 1 + (bars - 1 - i) * step;
            let level = levels.len().checked_sub(back).map_or(0.0, |at| levels[at]);
            seen(f64::from(level.clamp(0.0, 1.0)))
        })
        .collect()
}

/// Strength of the glow: the mean of the last 4 levels.
#[uniffi::export]
pub fn dictation_energy(levels: Vec<f32>) -> f64 {
    let recent = &levels[levels.len().saturating_sub(4)..];
    if recent.is_empty() {
        return 0.0;
    }
    seen(f64::from(recent.iter().sum::<f32>()) / recent.len() as f64)
}

/// One step of the glow, the same at every frame rate. The bars are not smoothed; the glow takes
/// `attack` 14 and `release` 5, and starts at the true level.
#[uniffi::export]
pub fn dictation_smooth(current: f64, target: f64, dt: f64, attack: f64, release: f64) -> f64 {
    let rate = if target > current { attack } else { release };
    current + (target - current) * (1.0 - (-rate * dt.clamp(0.0, 0.1)).exp())
}
