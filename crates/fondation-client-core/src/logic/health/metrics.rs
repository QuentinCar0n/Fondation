//! The fourteen categories (`HealthModels.swift`, `HealthAbout.swift`, `HealthChrome.swift`).

use crate::logic::charts::ChartHue;
use crate::logic::charts::values::rounded;
use crate::logic::plan::grouped;

/// In the order of the page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum HealthMetric {
    Steps,
    ActiveEnergy,
    ExerciseMinutes,
    RestingHeartRate,
    Hrv,
    WalkingHeartRate,
    HeartRate,
    Sleep,
    Weight,
    BodyFat,
    LeanBodyMass,
    Waist,
    MindfulMinutes,
    Workouts,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HealthSection {
    Activity,
    Heart,
    Sleep,
    Body,
    Mindfulness,
    Workouts,
}

pub(crate) const METRICS: [HealthMetric; 14] = [
    HealthMetric::Steps,
    HealthMetric::ActiveEnergy,
    HealthMetric::ExerciseMinutes,
    HealthMetric::RestingHeartRate,
    HealthMetric::Hrv,
    HealthMetric::WalkingHeartRate,
    HealthMetric::HeartRate,
    HealthMetric::Sleep,
    HealthMetric::Weight,
    HealthMetric::BodyFat,
    HealthMetric::LeanBodyMass,
    HealthMetric::Waist,
    HealthMetric::MindfulMinutes,
    HealthMetric::Workouts,
];

pub(crate) const SECTIONS: [HealthSection; 6] = [
    HealthSection::Activity,
    HealthSection::Heart,
    HealthSection::Sleep,
    HealthSection::Body,
    HealthSection::Mindfulness,
    HealthSection::Workouts,
];

/// What is known of a category before any data.
struct Row {
    wire: &'static str,
    title: &'static str,
    unit: &'static str,
    section: HealthSection,
    symbol: &'static str,
    /// In display units.
    goal: Option<f64>,
    higher_is_better: Option<bool>,
    about: &'static str,
}

/// In the order of the enum.
const ROWS: [Row; 14] = [
    Row {
        wire: "steps",
        title: "Steps",
        unit: "steps",
        section: HealthSection::Activity,
        symbol: "figure.walk",
        goal: Some(10_000.0),
        higher_is_better: Some(true),
        about: "Steps counted by your iPhone and Apple Watch, merged so a step is never counted twice. The daily total resets at midnight.",
    },
    Row {
        wire: "activeEnergy",
        title: "Active Energy",
        unit: "kcal",
        section: HealthSection::Activity,
        symbol: "flame.fill",
        goal: None,
        higher_is_better: Some(true),
        about: "Energy burned by movement and exercise, above what your body uses at rest. It is an estimate from heart rate and motion.",
    },
    Row {
        wire: "exerciseMinutes",
        title: "Exercise",
        unit: "min",
        section: HealthSection::Activity,
        symbol: "figure.run",
        goal: Some(30.0),
        higher_is_better: Some(true),
        about: "Minutes of movement at the intensity of a brisk walk or more. A common target is 30 minutes a day.",
    },
    Row {
        wire: "restingHeartRate",
        title: "Resting Heart Rate",
        unit: "bpm",
        section: HealthSection::Heart,
        symbol: "heart.fill",
        goal: None,
        higher_is_better: Some(false),
        about: "Your heart rate while you are calm and still, usually measured several times a day. It tends to go down as fitness improves and up with stress, illness or poor sleep.",
    },
    Row {
        wire: "hrv",
        title: "Heart Rate Variability",
        unit: "ms",
        section: HealthSection::Heart,
        symbol: "waveform.path.ecg",
        goal: None,
        higher_is_better: Some(true),
        about: "The variation in time between heartbeats (SDNN). It changes a lot from day to day: the trend over weeks says more than one reading.",
    },
    Row {
        wire: "walkingHeartRate",
        title: "Walking Heart Rate",
        unit: "bpm",
        section: HealthSection::Heart,
        symbol: "figure.walk.motion",
        goal: None,
        higher_is_better: Some(false),
        about: "Your average heart rate while walking during the day. Lower values over time often follow better fitness.",
    },
    Row {
        wire: "heartRate",
        title: "Heart Rate",
        unit: "bpm",
        section: HealthSection::Heart,
        symbol: "heart.fill",
        goal: None,
        higher_is_better: None,
        about: "Heart rate readings through the day: the line is the daily average, the band runs from the lowest to the highest reading.",
    },
    Row {
        wire: "sleep",
        title: "Sleep",
        unit: "hr",
        section: HealthSection::Sleep,
        symbol: "bed.double.fill",
        goal: Some(8.0),
        higher_is_better: Some(true),
        about: "Time asleep each night, from the source that recorded the most detail. Stages (deep, core, REM, awake) come from Apple Watch.",
    },
    Row {
        wire: "weight",
        title: "Weight",
        unit: "kg",
        section: HealthSection::Body,
        symbol: "scalemass.fill",
        goal: None,
        higher_is_better: None,
        about: "Weigh-ins from a connected scale or entered by hand. Daily weight moves with water and meals, so watch the weekly trend.",
    },
    Row {
        wire: "bodyFat",
        title: "Body Fat",
        unit: "%",
        section: HealthSection::Body,
        symbol: "percent",
        goal: None,
        higher_is_better: None,
        about: "The share of your weight that is fat, from a smart scale or entered by hand. Readings vary with hydration.",
    },
    Row {
        wire: "leanBodyMass",
        title: "Lean Body Mass",
        unit: "kg",
        section: HealthSection::Body,
        symbol: "figure.strengthtraining.traditional",
        goal: None,
        higher_is_better: None,
        about: "Your weight minus body fat, from a smart scale or computed from weight and body fat.",
    },
    Row {
        wire: "waist",
        title: "Waist Circumference",
        unit: "cm",
        section: HealthSection::Body,
        symbol: "ruler",
        goal: None,
        higher_is_better: None,
        about: "Waist circumference entered in Apple Health. Measure at the same place and time of day for a fair comparison.",
    },
    Row {
        wire: "mindfulMinutes",
        title: "Mindful Minutes",
        unit: "min",
        section: HealthSection::Mindfulness,
        symbol: "brain.head.profile",
        goal: Some(10.0),
        higher_is_better: Some(true),
        about: "Minutes of mindfulness sessions logged in Apple Health by mindfulness and breathing apps.",
    },
    Row {
        wire: "workouts",
        title: "Workouts",
        unit: "min",
        section: HealthSection::Workouts,
        symbol: "figure.mixed.cardio",
        goal: None,
        higher_is_better: Some(true),
        about: "Minutes of recorded workouts each day, from Apple Watch and fitness apps, with the activity of each session.",
    },
];

impl HealthMetric {
    fn row(self) -> &'static Row {
        &ROWS[self as usize]
    }

    pub(crate) fn wire(self) -> &'static str {
        self.row().wire
    }

    pub(crate) fn from_wire(s: &str) -> Option<Self> {
        METRICS.into_iter().find(|m| m.wire() == s)
    }

    pub(crate) fn title(self) -> &'static str {
        self.row().title
    }

    pub(crate) fn section(self) -> HealthSection {
        self.row().section
    }

    pub(crate) fn goal(self) -> Option<f64> {
        self.row().goal
    }

    pub(crate) fn higher_is_better(self) -> Option<bool> {
        self.row().higher_is_better
    }

    /// The days add up; else each is a measure.
    pub(crate) fn is_total(self) -> bool {
        matches!(
            self,
            Self::Steps
                | Self::ActiveEnergy
                | Self::ExerciseMinutes
                | Self::Sleep
                | Self::MindfulMinutes
                | Self::Workouts
        )
    }

    /// Sleep is kept in minutes and shown in hours.
    pub(crate) fn display(self, stored: f64) -> f64 {
        if self == Self::Sleep {
            stored / 60.0
        } else {
            stored
        }
    }

    /// "8,412 steps", "7 h 32 min", "19.6%". `v`: in display units.
    pub(crate) fn format(self, v: f64) -> String {
        if self == Self::Sleep {
            let minutes = (v * 60.0).round() as i64;
            return match (minutes / 60, minutes % 60) {
                (0, m) => format!("{m} min"),
                (h, 0) => format!("{h} h"),
                (h, m) => format!("{h} h {m} min"),
            };
        }
        let n = self.format_number(v);
        match self.row().unit {
            "%" => format!("{n}%"),
            unit => format!("{n} {unit}"),
        }
    }

    /// Without the unit; sleep keeps its own.
    pub(crate) fn format_bare(self, v: f64) -> String {
        if self == Self::Sleep {
            self.format(v)
        } else {
            self.format_number(v)
        }
    }

    fn format_number(self, v: f64) -> String {
        let decimals = match self {
            Self::Weight | Self::LeanBodyMass | Self::BodyFat | Self::Waist => 1,
            _ => 0,
        };
        number(v, decimals)
    }
}

impl HealthSection {
    pub(crate) fn title(self) -> &'static str {
        match self {
            Self::Activity => "Activity",
            Self::Heart => "Heart",
            Self::Sleep => "Sleep",
            Self::Body => "Body Measurements",
            Self::Mindfulness => "Mindfulness",
            Self::Workouts => "Workouts",
        }
    }

    fn symbol(self) -> &'static str {
        match self {
            Self::Activity => "flame.fill",
            Self::Heart => "heart.fill",
            Self::Sleep => "bed.double.fill",
            Self::Body => "figure.arms.open",
            Self::Mindfulness => "brain.head.profile",
            Self::Workouts => "figure.run",
        }
    }

    /// The same on the card, the chart, the page and the setup.
    pub(crate) fn hue(self) -> ChartHue {
        match self {
            Self::Activity => ChartHue::Orange,
            Self::Heart => ChartHue::Red,
            Self::Sleep => ChartHue::Purple,
            Self::Body => ChartHue::Blue,
            Self::Mindfulness => ChartHue::Mint,
            Self::Workouts => ChartHue::Green,
        }
    }
}

/// "12,345.6": English separators, a tie goes to the even digit.
pub(crate) fn number(v: f64, decimals: usize) -> String {
    let text = rounded(v, decimals);
    let (whole, fraction) = text.split_once('.').unwrap_or((&text, ""));
    let minus = whole.starts_with('-');
    let whole = whole
        .trim_start_matches('-')
        .parse()
        .map_or(whole.into(), grouped);
    let sign = if minus { "-" } else { "" };
    if fraction.is_empty() {
        format!("{sign}{whole}")
    } else {
        format!("{sign}{whole}.{fraction}")
    }
}

/// A whole number, or one decimal.
pub(crate) fn short_number(v: f64) -> String {
    number(v, usize::from(v.round() != v))
}

/// "+6.2%", "-12%", "0%".
pub(crate) fn percent(v: f64) -> String {
    let r = (v * 10.0).round() / 10.0;
    let digits = usize::from(r.abs() < 10.0 && r != r.round());
    match r {
        _ if r > 0.0 => format!("+{r:.digits$}%"),
        _ if r < 0.0 => format!("{r:.digits$}%"),
        _ => "0%".into(),
    }
}

/// A category, for the setup, the settings and the page about it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthMetricInfo {
    pub metric: HealthMetric,
    pub title: String,
    /// "steps", "bpm"; "hr" for sleep, which is written in hours and minutes.
    pub unit: String,
    pub section: HealthSection,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub hue: ChartHue,
    /// Bars from zero for the days that add up, else a line.
    pub is_total: bool,
    pub goal: Option<f64>,
    pub higher_is_better: Option<bool>,
    /// Not medical advice.
    pub about: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthSectionInfo {
    pub section: HealthSection,
    pub title: String,
    pub symbol: String,
    pub hue: ChartHue,
    pub metrics: Vec<HealthMetricInfo>,
}

pub(crate) fn info(metric: HealthMetric) -> HealthMetricInfo {
    let r = metric.row();
    HealthMetricInfo {
        metric,
        title: r.title.into(),
        unit: r.unit.into(),
        section: r.section,
        symbol: r.symbol.into(),
        hue: r.section.hue(),
        is_total: metric.is_total(),
        goal: r.goal,
        higher_is_better: r.higher_is_better,
        about: r.about.into(),
    }
}

pub(crate) fn section_info(section: HealthSection) -> HealthSectionInfo {
    HealthSectionInfo {
        section,
        title: section.title().into(),
        symbol: section.symbol().into(),
        hue: section.hue(),
        metrics: METRICS
            .into_iter()
            .filter(|m| m.section() == section)
            .map(info)
            .collect(),
    }
}

/// The sections in the order of the page, each with its categories.
#[uniffi::export]
pub fn health_sections() -> Vec<HealthSectionInfo> {
    SECTIONS.map(section_info).into()
}

/// "8,412 steps", "7 h 30 min": for the labels of a chart. `value` in display units.
#[uniffi::export]
pub fn health_value_text(metric: HealthMetric, value: f64) -> String {
    metric.format(value)
}
