//! Where the sign-in of each site stands in one tab, and when Fondation looks in the managers again.

use std::collections::HashMap;
use std::time::{Duration, Instant};

/// A page without a password field for this long ends the sign-in. A form that is back sooner is the
/// same sign-in: pages show it late, or go through an empty page.
const LEFT: Duration = Duration::from_secs(10);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Step {
    /// Looking in the managers, or waiting for the approval.
    Asking,
    Filled,
    /// The site did not accept the saved login.
    NotAccepted,
    /// The user said no, nobody answered, or a manager is locked: no card, and the next page looks
    /// again.
    Stopped,
    /// No manager has it: the usual card.
    ByHand,
    /// It is in a manager that cannot fill the page: the card says so.
    InManager,
}

/// How the request for a password came back.
#[derive(Debug, Clone, Copy, Default)]
pub(super) struct Back {
    /// A new document, or the same one after its form was sent.
    pub anew: bool,
    /// The agent opened this address: it did not send the form.
    pub opened: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Next {
    /// Look in the managers. The step is `Asking` until `settle`.
    Look,
    /// The site just refused the saved login.
    Refused,
    Keep,
}

struct State {
    step: Step,
    /// Since when the page asks for no password.
    left: Option<Instant>,
}

#[derive(Default)]
pub(super) struct Steps(HashMap<String, State>);

impl Steps {
    pub fn get(&self, site: &str) -> Option<Step> {
        self.0.get(site).map(|s| s.step)
    }

    pub fn settle(&mut self, site: String, step: Step) {
        self.0.insert(site, State { step, left: None });
    }

    /// The site asks for a password.
    pub fn asks(&mut self, site: &str, back: Back, now: Instant) -> Next {
        let over = |s: &State| s.left.is_some_and(|t| now.duration_since(t) >= LEFT);
        let next = match self.0.get(site) {
            Some(s) if s.step == Step::Asking => Next::Keep,
            Some(s) if over(s) => Next::Look,
            Some(s) => match s.step {
                Step::NotAccepted | Step::Asking => Next::Keep,
                Step::Filled if back.anew && !back.opened => Next::Refused,
                Step::Filled | Step::ByHand | Step::InManager if !back.opened => Next::Keep,
                _ => Next::Look,
            },
            None => Next::Look,
        };
        match next {
            Next::Look => self.settle(site.into(), Step::Asking),
            Next::Refused => self.settle(site.into(), Step::NotAccepted),
            Next::Keep => {
                if let Some(s) = self.0.get_mut(site) {
                    s.left = None;
                }
            }
        }
        next
    }

    /// The page asks for no password. False while a site still waits for its approval.
    pub fn free(&mut self, now: Instant) -> bool {
        for s in self.0.values_mut() {
            s.left.get_or_insert(now);
        }
        !self.0.values().any(|s| s.step == Step::Asking)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NEW: Back = Back {
        anew: true,
        opened: false,
    };
    const OPENED: Back = Back {
        anew: true,
        opened: true,
    };
    const SAME: Back = Back {
        anew: false,
        opened: false,
    };

    fn at(step: Step) -> Steps {
        let mut s = Steps::default();
        s.settle("a".into(), step);
        s
    }

    #[test]
    fn a_form_that_is_back_after_it_was_sent_was_refused() {
        let now = Instant::now();
        let mut s = at(Step::Filled);
        // Something else on the page changed: the form still waits for the agent.
        assert_eq!(s.asks("a", SAME, now), Next::Keep);
        assert_eq!(s.asks("a", NEW, now), Next::Refused);
        assert_eq!(s.get("a"), Some(Step::NotAccepted));
        // The same login is not tried again while the form stays.
        assert_eq!(s.asks("a", NEW, now), Next::Keep);
        assert_eq!(s.asks("a", OPENED, now), Next::Keep);
        // An empty page on the way to the form is not a sign-in.
        let mut s = at(Step::Filled);
        s.free(now);
        let soon = now + Duration::from_secs(1);
        assert_eq!(s.asks("a", NEW, soon), Next::Refused);
    }

    #[test]
    fn a_sign_in_page_that_comes_later_looks_again() {
        let now = Instant::now();
        let later = now + Duration::from_secs(60);
        for step in [
            Step::Filled,
            Step::NotAccepted,
            Step::Stopped,
            Step::ByHand,
            Step::InManager,
        ] {
            let mut s = at(step);
            assert!(s.free(now));
            // The time counts from the first page without the form.
            s.free(later - Duration::from_secs(1));
            assert_eq!(s.asks("a", NEW, later), Next::Look, "{step:?}");
            assert_eq!(s.get("a"), Some(Step::Asking));
        }
        // Another site has its own step.
        assert_eq!(at(Step::ByHand).asks("b", NEW, now), Next::Look);
    }

    #[test]
    fn an_address_that_is_opened_again_looks_again() {
        let now = Instant::now();
        for step in [Step::Filled, Step::Stopped, Step::ByHand, Step::InManager] {
            assert_eq!(at(step).asks("a", OPENED, now), Next::Look, "{step:?}");
        }
        assert_eq!(at(Step::ByHand).asks("a", NEW, now), Next::Keep);
        assert_eq!(at(Step::InManager).asks("a", NEW, now), Next::Keep);
        assert_eq!(at(Step::Stopped).asks("a", SAME, now), Next::Look);
    }

    #[test]
    fn a_request_that_waits_is_not_made_twice() {
        let now = Instant::now();
        let mut s = at(Step::Asking);
        assert!(!s.free(now));
        let later = now + Duration::from_secs(60);
        assert_eq!(s.asks("a", OPENED, later), Next::Keep);
        s.settle("a".into(), Step::Filled);
        assert_eq!(s.asks("a", SAME, later), Next::Keep);
    }
}
