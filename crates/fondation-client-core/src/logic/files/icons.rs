//! The icon a project brings (`ProjectIcons.swift`): when to read it, from the disk or from the
//! machine, and the crop of its empty margins. Drawing an image from the bytes is the app's.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use crate::logic::plan::{CallPlan, segment};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ProjectIconStep {
    /// Show what is in memory, or the generated icon.
    Nothing,
    /// Read `<folder>/<image_file>`, then call `disk_read`.
    ReadDisk {
        project_id: String,
        folder: String,
        image_file: String,
    },
    /// Ask the machine, with `If-None-Match` when `<folder>/<etag_file>` holds a value
    /// (`use_etag`), then call `fetched`. 10 s at most.
    Fetch {
        project_id: String,
        call: CallPlan,
        base: String,
        folder: String,
        etag_file: String,
        use_etag: bool,
    },
}

/// What to do with the answer of the machine.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProjectIconAnswer {
    /// The machine changed meanwhile, the icon did not, or the machine did not answer.
    Keep,
    /// Show the new image, and write both files.
    Show,
    /// The image cannot be drawn: the generated icon.
    Generated,
    /// The project has no icon: the generated one, and both files go.
    Remove,
}

#[derive(Default)]
struct Icons {
    base: Option<String>,
    ids: HashMap<String, String>,
    shown: HashSet<String>,
    missing: HashSet<String>,
    in_flight: HashSet<String>,
    revalidated: HashSet<String>,
}

/// Which icons are known for the machine in use. The app keeps the images.
#[derive(Default, uniffi::Object)]
pub struct ProjectIconStore {
    inner: Mutex<Icons>,
}

fn safe(s: &str, keep: &str) -> String {
    s.chars()
        .map(|c| match c.is_alphanumeric() || keep.contains(c) {
            true => c,
            false => '_',
        })
        .collect()
}

impl Icons {
    fn folder(&self) -> String {
        let base = self.base.as_deref().unwrap_or_default();
        format!("fondation-project-icons/{}", safe(&base.to_lowercase(), ""))
    }

    fn fetch(&mut self, id: &str, use_etag: bool) -> ProjectIconStep {
        let Some(base) = self.base.clone() else {
            return ProjectIconStep::Nothing;
        };
        self.in_flight.insert(id.into());
        self.revalidated.insert(id.into());
        ProjectIconStep::Fetch {
            project_id: id.into(),
            call: CallPlan::get(format!("/api/projects/{}/icon", segment(id))).seconds(10),
            base,
            folder: self.folder(),
            etag_file: format!("{}.etag", safe(id, "-_")),
            use_etag,
        }
    }

    /// Once per session is enough.
    fn revalidate(&mut self, id: &str) -> ProjectIconStep {
        if self.revalidated.contains(id) || self.in_flight.contains(id) {
            return ProjectIconStep::Nothing;
        }
        self.fetch(id, true)
    }
}

impl ProjectIconStore {
    fn lock(&self) -> MutexGuard<'_, Icons> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl ProjectIconStore {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    /// The machine and its projects (id by name), at each new shell. True: the machine is another
    /// one, drop the images in memory.
    pub fn sync(&self, base: String, ids_by_name: HashMap<String, String>) -> bool {
        let mut s = self.lock();
        let changed = s.base.as_ref() != Some(&base);
        if changed {
            *s = Icons {
                base: Some(base),
                ..Icons::default()
            };
        }
        s.ids = ids_by_name;
        changed
    }

    /// The project of a badge that knows only its name.
    pub fn project_id(&self, name: String) -> Option<String> {
        self.lock().ids.get(&name).cloned()
    }

    /// A view needs the icon of a project.
    pub fn request(&self, project_id: Option<String>, name: String) -> ProjectIconStep {
        let mut s = self.lock();
        let Some(id) = project_id.or_else(|| s.ids.get(&name).cloned()) else {
            return ProjectIconStep::Nothing;
        };
        if s.shown.contains(&id) {
            return s.revalidate(&id);
        }
        if s.base.is_none() || s.missing.contains(&id) || s.in_flight.contains(&id) {
            return ProjectIconStep::Nothing;
        }
        ProjectIconStep::ReadDisk {
            folder: s.folder(),
            image_file: format!("{}.img", safe(&id, "-_")),
            project_id: id,
        }
    }

    /// `drawn`: the file was there and gave an image, shown at once. Then ask the machine whether
    /// it is still the right one.
    pub fn disk_read(&self, project_id: String, drawn: bool) -> ProjectIconStep {
        let mut s = self.lock();
        if drawn {
            s.shown.insert(project_id.clone());
            return s.revalidate(&project_id);
        }
        if s.in_flight.contains(&project_id) {
            return ProjectIconStep::Nothing;
        }
        s.fetch(&project_id, false)
    }

    /// The answer of a `Fetch`, with its `base`. `drawn`: the bytes gave an image.
    pub fn fetched(
        &self,
        project_id: String,
        base: String,
        status: u16,
        drawn: bool,
    ) -> ProjectIconAnswer {
        let mut s = self.lock();
        if s.base.as_ref() != Some(&base) {
            return ProjectIconAnswer::Keep;
        }
        s.in_flight.remove(&project_id);
        let answer = match status {
            304 => return ProjectIconAnswer::Keep,
            // No answer: keep what is there.
            0 if s.shown.contains(&project_id) => return ProjectIconAnswer::Keep,
            0 => ProjectIconAnswer::Keep,
            200 if drawn => {
                s.shown.insert(project_id);
                return ProjectIconAnswer::Show;
            }
            200 => ProjectIconAnswer::Generated,
            _ => ProjectIconAnswer::Remove,
        };
        s.shown.remove(&project_id);
        s.missing.insert(project_id);
        answer
    }

    /// The folder of a project changed: forget its icon, and delete its `.img` file.
    pub fn invalidate(&self, project_id: String) {
        let mut s = self.lock();
        s.shown.remove(&project_id);
        s.missing.remove(&project_id);
        s.revalidated.remove(&project_id);
    }
}

/// A square inside an image.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct IconCrop {
    pub x: u32,
    pub y: u32,
    pub side: u32,
}

/// The square that holds the visible pixels of an icon, none when there is less than 6 % to gain.
/// `alpha`: one byte per pixel, line by line from the top. Icons are kept at 256 pixels at most.
#[uniffi::export]
pub fn icon_crop(alpha: Vec<u8>, width: u32, height: u32) -> Option<IconCrop> {
    let (w, h) = (width as usize, height as usize);
    if !(9..=1024).contains(&w) || !(9..=1024).contains(&h) || alpha.len() < w * h {
        return None;
    }
    let (mut min_x, mut min_y, mut max_x, mut max_y) = (w, h, 0, 0);
    for (y, row) in alpha.chunks_exact(w).take(h).enumerate() {
        let visible = |a: &u8| *a > 24;
        let Some(first) = row.iter().position(visible) else {
            continue;
        };
        let last = row.iter().rposition(visible).unwrap_or(first);
        min_x = min_x.min(first);
        max_x = max_x.max(last);
        min_y = min_y.min(y);
        max_y = y;
    }
    if min_x == w {
        return None;
    }
    let side = (max_x - min_x + 1).max(max_y - min_y + 1);
    if side as f64 >= w.min(h) as f64 * 0.94 {
        return None;
    }
    let origin = |min: usize, max: usize, size: usize| {
        let center = (min + max).div_ceil(2);
        center.saturating_sub(side / 2).min(size - side) as u32
    };
    Some(IconCrop {
        x: origin(min_x, max_x, w),
        y: origin(min_y, max_y, h),
        side: side as u32,
    })
}
