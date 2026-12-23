//! The banners above the composer (`ThreadBannerStack`): which ones show for the open thread, in what
//! order, with what words and buttons. The app draws them and does what a button names.

use crate::logic::text::human_error::error_title;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BannerTone {
    Neutral,
    Warning,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BannerIcon {
    Update,
    Clock,
    Alarm,
    Check,
    Delegated,
    Stop,
    Warning,
    Approval,
    Question,
    Limit,
    MessageFailed,
}

/// What a button does. `argument` of the action: a thread, an account, a time.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BannerVerb {
    OpenProviders,
    Disconnect,
    RefreshShell,
    /// Clears the snooze.
    Wake,
    Unsettle,
    OpenEnvironments,
    ForceStop,
    OpenThread,
    ContinueWithAccount,
    CancelAutoResume,
    ResumeNow,
    ResumeAtReset,
    /// `argument`: the time, in milliseconds.
    SnoozeUntil,
    CopyLimitRequest,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BannerAction {
    pub verb: BannerVerb,
    pub title: String,
    pub argument: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadBanner {
    /// Stable while the banner is about the same thing; what the app remembers when it is dismissed.
    pub id: String,
    pub tone: BannerTone,
    pub icon: BannerIcon,
    pub title: String,
    pub detail: String,
    /// Long text behind "Show more"; empty: none.
    pub long_detail: String,
    /// At the end of the line: the seconds of a stop.
    pub trailing: String,
    pub actions: Vec<BannerAction>,
    /// The label of the cross; empty: the banner cannot be dismissed.
    pub dismiss: String,
    /// The highest shows first when only one has room.
    pub priority: u8,
}

/// A sub-agent or a side chat of the open thread that waits for the user.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WaitingChild {
    pub thread_id: String,
    pub title: String,
    pub is_side_chat: bool,
    /// An approval, else a question.
    pub wants_approval: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BannerAccount {
    pub id: String,
    pub label: String,
}

/// What is known of the open thread. Times are Unix milliseconds.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct BannerFacts {
    pub now_ms: i64,
    pub thread_id: String,
    /// `kind` of the run state.
    pub run_kind: String,
    pub run_id: String,
    pub run_code: Option<String>,
    pub run_message: Option<String>,
    /// The timeline already shows the error of this run.
    pub error_in_timeline: bool,
    /// Label of the thread's provider.
    pub agent: Option<String>,
    pub snoozed_until_ms: Option<i64>,
    pub settled_at_ms: Option<i64>,
    pub link_origin: Option<String>,
    pub stop_requested_ms: Option<i64>,
    pub force_stopping: bool,
    pub reset_at_ms: Option<i64>,
    /// `at 3:04 PM`, `Jan 5 at 3:04 PM`: written by the app, in the user's clock.
    pub reset_text: String,
    pub auto_resume: bool,
    /// Other accounts of the provider that can go on now.
    pub accounts: Vec<BannerAccount>,
    /// Not those already shown above the composer.
    pub children: Vec<WaitingChild>,
    pub send_failure: Option<String>,
    /// The connection or a pending question is why the message did not leave.
    pub send_blocked: bool,
}

/// A snooze without an end is stored as a date this far away.
const INDEFINITELY_MS: i64 = 253_402_300_000_000;
/// A stop not done after this long is told as such.
const STOP_PATIENCE_S: i64 = 8;

/// `<1m`, `5m`, `2h`, `2h 5m`, `3d`.
#[uniffi::export]
pub fn snooze_left(ms: i64) -> String {
    let m = ms / 60_000;
    let h = m / 60;
    match () {
        _ if m < 1 => "<1m".into(),
        _ if m < 60 => format!("{m}m"),
        _ if h >= 24 => format!("{}d", h / 24),
        _ if m % 60 == 0 => format!("{h}h"),
        _ => format!("{h}h {}m", m % 60),
    }
}

/// How often the banners must be asked for again, in seconds; 0: only when the thread changes.
#[uniffi::export]
pub fn banner_clock_seconds(facts: BannerFacts) -> u32 {
    if facts.snoozed_until_ms.is_some()
        || facts.stop_requested_ms.is_some()
        || facts.run_kind == "paused_usage_limit"
    {
        1
    } else if facts.settled_at_ms.is_some() {
        30
    } else {
        0
    }
}

fn banner(
    id: String,
    tone: BannerTone,
    icon: BannerIcon,
    title: impl Into<String>,
) -> ThreadBanner {
    ThreadBanner {
        id,
        tone,
        icon,
        title: title.into(),
        detail: String::new(),
        long_detail: String::new(),
        trailing: String::new(),
        actions: vec![],
        dismiss: String::new(),
        priority: 0,
    }
}

fn action(verb: BannerVerb, title: impl Into<String>) -> BannerAction {
    BannerAction {
        verb,
        title: title.into(),
        argument: String::new(),
    }
}

/// The daemon speaks another protocol than this app.
#[uniffi::export]
pub fn version_banner(name: String, daemon_version: String, protocol: u16) -> ThreadBanner {
    let app = fondation_protocol::PROTOCOL_VERSION;
    ThreadBanner {
        detail: format!(
            "Server {daemon_version} (protocol {protocol}), this app expects protocol {app}."
        ),
        actions: vec![
            action(BannerVerb::OpenProviders, "Update all"),
            action(BannerVerb::Disconnect, "Disconnect server"),
            action(BannerVerb::RefreshShell, "Retry"),
        ],
        dismiss: "Dismiss update notice".into(),
        priority: 1,
        ..banner(
            format!("version:{daemon_version}"),
            BannerTone::Warning,
            BannerIcon::Update,
            format!("{name} runs a different version"),
        )
    }
}

/// The banners of the open thread, in the order of the stack.
#[uniffi::export]
pub fn thread_banners(facts: BannerFacts) -> Vec<ThreadBanner> {
    let mut out = vec![];
    out.extend(lifecycle(&facts));
    out.extend(delegated(&facts));
    out.extend(stopping(&facts));
    out.extend(waiting(&facts));
    out.extend(limit(&facts));
    out.extend(not_sent(&facts));
    out.extend(failed(&facts));
    out
}

fn lifecycle(f: &BannerFacts) -> Option<ThreadBanner> {
    let id = format!("lifecycle:{}", f.thread_id);
    let snoozed = f.snoozed_until_ms.filter(|t| *t > f.now_ms);
    if let Some(until) = snoozed {
        let title = if until >= INDEFINITELY_MS {
            "Snoozed".into()
        } else {
            format!("Snoozed, {} left", snooze_left(until - f.now_ms))
        };
        return Some(ThreadBanner {
            actions: vec![action(BannerVerb::Wake, "Wake now")],
            ..banner(id, BannerTone::Neutral, BannerIcon::Clock, title)
        });
    }
    if let Some(at) = f.settled_at_ms {
        let age = crate::logic::text::format::relative_age(at, f.now_ms);
        return Some(ThreadBanner {
            actions: vec![action(BannerVerb::Unsettle, "Un-settle")],
            ..banner(
                id,
                BannerTone::Neutral,
                BannerIcon::Check,
                format!("Settled {age}"),
            )
        });
    }
    f.snoozed_until_ms.map(|_| ThreadBanner {
        actions: vec![action(BannerVerb::Wake, "Dismiss")],
        ..banner(
            id,
            BannerTone::Neutral,
            BannerIcon::Alarm,
            "Woke from snooze",
        )
    })
}

fn delegated(f: &BannerFacts) -> Option<ThreadBanner> {
    (f.link_origin.as_deref() == Some("delegate-remote")).then(|| ThreadBanner {
        detail: "Delegated from another machine. Connect to it to open the parent thread.".into(),
        actions: vec![action(BannerVerb::OpenEnvironments, "Open Environments")],
        dismiss: "Dismiss".into(),
        ..banner(
            format!("delegated:{}", f.thread_id),
            BannerTone::Neutral,
            BannerIcon::Delegated,
            "Delegated thread",
        )
    })
}

fn is_working(kind: &str) -> bool {
    matches!(
        kind,
        "starting" | "running" | "compacting" | "awaiting_checkpoint"
    )
}

fn stopping(f: &BannerFacts) -> Option<ThreadBanner> {
    let asked = f.stop_requested_ms.filter(|_| is_working(&f.run_kind))?;
    let seconds = ((f.now_ms - asked) / 1000).max(1);
    let id = format!("stop:{}", f.thread_id);
    let trailing = format!("{seconds}s");
    if seconds <= STOP_PATIENCE_S {
        return Some(ThreadBanner {
            trailing,
            ..banner(id, BannerTone::Neutral, BannerIcon::Stop, "Stopping")
        });
    }
    let title = if f.force_stopping {
        "Force stopping..."
    } else {
        "Force stop"
    };
    Some(ThreadBanner {
        detail: "It may be short on memory. Force stop kills its processes.".into(),
        trailing,
        actions: vec![action(BannerVerb::ForceStop, title)],
        ..banner(
            id,
            BannerTone::Warning,
            BannerIcon::Warning,
            "Agent not responding to Stop",
        )
    })
}

fn waiting(f: &BannerFacts) -> Option<ThreadBanner> {
    let first = f.children.first()?;
    if f.run_kind == "awaiting_input" {
        return None;
    }
    let title = if f.children.iter().all(|c| c.is_side_chat) {
        "Side chat waiting"
    } else {
        "Subagent waiting"
    };
    let (icon, open) = if first.wants_approval {
        (BannerIcon::Approval, "Open approval")
    } else {
        (BannerIcon::Question, "Open question")
    };
    let titles: Vec<&str> = f.children.iter().map(|c| c.title.as_str()).collect();
    Some(ThreadBanner {
        detail: titles.join(", "),
        actions: vec![BannerAction {
            argument: first.thread_id.clone(),
            ..action(BannerVerb::OpenThread, open)
        }],
        ..banner(
            format!("waiting:{}", f.thread_id),
            BannerTone::Neutral,
            icon,
            title,
        )
    })
}

fn limit(f: &BannerFacts) -> Option<ThreadBanner> {
    if f.run_kind != "paused_usage_limit" {
        return None;
    }
    let ahead = f.reset_at_ms.filter(|t| *t > f.now_ms);
    let when = &f.reset_text;
    let detail = match f.reset_at_ms {
        None => "Reset time unavailable; retry manually".into(),
        Some(_) if ahead.is_none() => format!("Reset {when}"),
        Some(_) if f.auto_resume => format!("Resumes {when}"),
        Some(_) => format!("Resets {when}"),
    };
    let mut actions: Vec<BannerAction> = f
        .accounts
        .iter()
        .map(|a| BannerAction {
            argument: a.id.clone(),
            ..action(
                BannerVerb::ContinueWithAccount,
                format!("Continue with {}", a.label),
            )
        })
        .collect();
    actions.push(match ahead {
        None => action(BannerVerb::ResumeNow, "Resume now"),
        Some(_) if f.auto_resume => action(BannerVerb::CancelAutoResume, "Cancel auto-resume"),
        Some(_) => action(BannerVerb::ResumeAtReset, "Resume at reset"),
    });
    if let Some(reset) = ahead {
        actions.push(if f.snoozed_until_ms.is_some_and(|t| t > f.now_ms) {
            action(BannerVerb::Wake, "Wake now")
        } else {
            BannerAction {
                argument: reset.to_string(),
                ..action(BannerVerb::SnoozeUntil, "Snooze until reset")
            }
        });
    }
    Some(ThreadBanner {
        detail,
        actions,
        priority: 2,
        ..banner(
            format!("limit:{}", f.thread_id),
            BannerTone::Warning,
            BannerIcon::Limit,
            "Usage limit reached",
        )
    })
}

fn not_sent(f: &BannerFacts) -> Option<ThreadBanner> {
    let failure = f.send_failure.as_ref()?;
    let detail = if f.send_blocked {
        "Try replying after the connection or pending input is resolved."
    } else {
        ""
    };
    Some(ThreadBanner {
        detail: detail.into(),
        long_detail: if failure.starts_with("Message not sent.") {
            String::new()
        } else {
            failure.clone()
        },
        dismiss: "Dismiss".into(),
        priority: 3,
        ..banner(
            format!("send:{}", f.thread_id),
            BannerTone::Error,
            BannerIcon::MessageFailed,
            "Message not sent",
        )
    })
}

/// The limit an administrator of the workspace can raise.
fn is_workspace_limit(code: Option<&str>, message: &str) -> bool {
    code == Some("subscription_sharing_usage_limit_exceeded")
        || message.to_lowercase().contains("workspace's limit")
}

fn failed(f: &BannerFacts) -> Option<ThreadBanner> {
    if f.run_kind != "failed" || f.error_in_timeline {
        return None;
    }
    let message = f
        .run_message
        .clone()
        .unwrap_or_else(|| "The run failed.".into());
    let ask = is_workspace_limit(f.run_code.as_deref(), &message);
    Some(ThreadBanner {
        actions: ask
            .then(|| action(BannerVerb::CopyLimitRequest, "Copy request for admin"))
            .into_iter()
            .collect(),
        long_detail: message,
        dismiss: "Dismiss error".into(),
        priority: 2,
        ..banner(
            format!("error:{}:{}", f.thread_id, f.run_id),
            BannerTone::Error,
            BannerIcon::Warning,
            error_title(f.run_code.clone(), f.agent.clone()),
        )
    })
}

/// What "Copy request for admin" copies.
#[uniffi::export]
pub fn limit_request_text(machine: String, thread_id: String, message: String) -> String {
    format!("Please check Fondation on {machine}: thread {thread_id} failed with \"{message}\".")
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_800_000_000_000;

    fn facts(kind: &str) -> BannerFacts {
        BannerFacts {
            now_ms: NOW,
            thread_id: "t".into(),
            run_kind: kind.into(),
            ..BannerFacts::default()
        }
    }

    fn one(f: BannerFacts) -> ThreadBanner {
        let mut all = thread_banners(f);
        assert_eq!(all.len(), 1, "{all:?}");
        all.remove(0)
    }

    fn titles(b: &ThreadBanner) -> Vec<&str> {
        b.actions.iter().map(|a| a.title.as_str()).collect()
    }

    #[test]
    fn a_resting_thread_has_no_banner() {
        assert!(thread_banners(facts("idle")).is_empty());
        assert_eq!(banner_clock_seconds(facts("idle")), 0);
    }

    #[test]
    fn a_snooze_comes_before_settled_and_tells_when_it_ended() {
        let mut f = facts("idle");
        f.settled_at_ms = Some(NOW - 5 * 60_000);
        assert_eq!(one(f.clone()).title, "Settled 5m");
        assert_eq!(banner_clock_seconds(f.clone()), 30);
        f.snoozed_until_ms = Some(NOW + 125 * 60_000);
        assert_eq!(one(f.clone()).title, "Snoozed, 2h 5m left");
        assert_eq!(banner_clock_seconds(f.clone()), 1);
        f.snoozed_until_ms = Some(INDEFINITELY_MS);
        assert_eq!(one(f.clone()).title, "Snoozed");
        f.snoozed_until_ms = Some(NOW - 1);
        f.settled_at_ms = None;
        let woke = one(f);
        assert_eq!(
            (woke.title.as_str(), titles(&woke)),
            ("Woke from snooze", vec!["Dismiss"])
        );
    }

    #[test]
    fn times_left() {
        for (minutes, text) in [
            (0, "<1m"),
            (5, "5m"),
            (120, "2h"),
            (1439, "23h 59m"),
            (2880, "2d"),
        ] {
            assert_eq!(snooze_left(minutes * 60_000), text);
        }
    }

    #[test]
    fn a_stop_that_does_not_come_can_be_forced() {
        let mut f = facts("running");
        f.stop_requested_ms = Some(NOW - 8_000);
        let soon = one(f.clone());
        assert_eq!(
            (soon.title.as_str(), soon.trailing.as_str()),
            ("Stopping", "8s")
        );
        f.stop_requested_ms = Some(NOW - 9_000);
        assert_eq!(titles(&one(f.clone())), ["Force stop"]);
        f.force_stopping = true;
        assert_eq!(titles(&one(f.clone())), ["Force stopping..."]);
        f.run_kind = "idle".into();
        assert!(thread_banners(f).is_empty());
    }

    #[test]
    fn children_that_wait_are_named() {
        let child = |id: &str, side, approval| WaitingChild {
            thread_id: id.into(),
            title: id.to_uppercase(),
            is_side_chat: side,
            wants_approval: approval,
        };
        let mut f = facts("running");
        f.children = vec![child("a", true, false), child("b", false, true)];
        let b = one(f.clone());
        assert_eq!(
            (b.title.as_str(), b.detail.as_str()),
            ("Subagent waiting", "A, B")
        );
        assert_eq!(
            (b.actions[0].title.as_str(), b.actions[0].argument.as_str()),
            ("Open question", "a")
        );
        f.run_kind = "awaiting_input".into();
        assert!(thread_banners(f).is_empty());
    }

    #[test]
    fn a_usage_limit_offers_what_can_be_done() {
        let mut f = facts("paused_usage_limit");
        assert_eq!(
            one(f.clone()).detail,
            "Reset time unavailable; retry manually"
        );
        f.reset_at_ms = Some(NOW + 1);
        f.reset_text = "at 3:04 PM".into();
        f.accounts = vec![BannerAccount {
            id: "x".into(),
            label: "Work".into(),
        }];
        let b = one(f.clone());
        assert_eq!(b.detail, "Resets at 3:04 PM");
        assert_eq!(
            titles(&b),
            [
                "Continue with Work",
                "Resume at reset",
                "Snooze until reset"
            ]
        );
        f.auto_resume = true;
        f.accounts.clear();
        let b = one(f.clone());
        assert_eq!(
            (b.detail.as_str(), titles(&b)[0]),
            ("Resumes at 3:04 PM", "Cancel auto-resume")
        );
        f.reset_at_ms = Some(NOW);
        let b = one(f);
        assert_eq!(
            (b.detail.as_str(), titles(&b)),
            ("Reset at 3:04 PM", vec!["Resume now"])
        );
    }

    #[test]
    fn failures_are_told_once() {
        let mut f = facts("failed");
        f.run_code = Some("subscription_sharing_usage_limit_exceeded".into());
        f.agent = Some("Claude (Work)".into());
        let b = one(f.clone());
        assert_eq!(b.title, "Claude usage limit reached");
        assert_eq!(b.long_detail, "The run failed.");
        assert_eq!(titles(&b), ["Copy request for admin"]);
        f.error_in_timeline = true;
        assert!(thread_banners(f.clone()).is_empty());
        f.send_failure = Some("Message not sent. The connection to the host was lost.".into());
        f.send_blocked = true;
        let b = one(f);
        assert!(b.long_detail.is_empty() && b.detail.starts_with("Try replying"));
    }

    #[test]
    fn another_protocol_is_told() {
        let b = version_banner("PC".into(), "0.3.0".into(), 3);
        assert_eq!(
            b.detail,
            "Server 0.3.0 (protocol 3), this app expects protocol 2."
        );
        assert_eq!(titles(&b), ["Update all", "Disconnect server", "Retry"]);
    }
}
