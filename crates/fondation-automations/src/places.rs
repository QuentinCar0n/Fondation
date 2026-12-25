//! How many issues are worked on at the same time: one for the whole daemon. An issue that waits
//! for the user does not count, so the next one can start. Its agent goes on by itself once it has
//! its answer, also when another issue is at work by then: no new one starts until both are done.

use std::sync::Arc;

use tokio::sync::watch;

/// Issues of one night that can wait for the user while another one is at work: each keeps the
/// process of its agent.
pub const MAX_WAITING: usize = 3;

/// The number of issues at work.
pub struct Places(watch::Sender<usize>);

impl Places {
    pub fn new() -> Arc<Self> {
        Arc::new(Self(watch::Sender::new(0)))
    }

    /// A place for a new issue. `None` while another one is at work.
    pub fn try_start(self: &Arc<Self>) -> Option<Place> {
        let free = self.0.send_if_modified(|n| {
            let free = *n == 0;
            *n += usize::from(free);
            free
        });
        free.then(|| Place {
            places: Arc::clone(self),
            working: true,
        })
    }

    /// Returns when nobody is at work.
    pub async fn free(&self) {
        let _ = self.0.subscribe().wait_for(|n| *n == 0).await;
    }
}

/// The place of one issue, given back when it ends.
pub struct Place {
    places: Arc<Places>,
    working: bool,
}

impl Place {
    /// `false` while the agent waits for the user.
    pub fn set_working(&mut self, working: bool) {
        if self.working != working {
            self.working = working;
            self.places
                .0
                .send_modify(|n| if working { *n += 1 } else { *n -= 1 });
        }
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        self.set_working(false);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_waiting_issue_leaves_its_place_and_an_answered_one_counts_again() {
        let places = Places::new();
        let mut first = places.try_start().unwrap();
        assert!(places.try_start().is_none());
        first.set_working(false);
        let second = places.try_start().unwrap();
        first.set_working(true);
        drop(second);
        assert!(places.try_start().is_none(), "the first one works again");
        drop(first);
        assert!(places.try_start().is_some());
    }
}
