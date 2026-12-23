use crate::computer::mcp::COMPUTER_USE_SUPPORTED;
use crate::model::BotMode;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BotTemplate {
    Assistant,
    OpsNight,
    AppOperator,
    Empty,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TemplateDefaults {
    pub persona: String,
    pub mode: BotMode,
    pub allowed_apps: Vec<String>,
}

fn apps(ids: &[&str]) -> Vec<String> {
    ids.iter().map(|s| (*s).to_string()).collect()
}

pub fn template_defaults(t: BotTemplate) -> TemplateDefaults {
    match t {
        // Windows: no Mail, no calendar, no app to drive.
        BotTemplate::Assistant if !COMPUTER_USE_SUPPORTED => TemplateDefaults {
            persona: "You are a personal assistant running on the user's Windows PC. You take \
                      notes, keep files tidy, run commands and follow up on what is pending. You \
                      stay concise and ask before doing anything irreversible."
                .into(),
            mode: BotMode::Auto,
            allowed_apps: Vec::new(),
        },
        BotTemplate::OpsNight if !COMPUTER_USE_SUPPORTED => TemplateDefaults {
            persona: "You are a night ops agent. You run builds and tests while the user is away, \
                      watch for failures and leave a clear report of what passed, what failed and \
                      what you changed."
                .into(),
            mode: BotMode::Auto,
            allowed_apps: Vec::new(),
        },
        // No computer tools there: it says so instead of describing a screen it cannot see.
        BotTemplate::AppOperator if !COMPUTER_USE_SUPPORTED => TemplateDefaults {
            persona: "You work for the user one step at a time and describe what you are about to \
                      do. You cannot see or drive the screen of this PC: use the shell and files, \
                      and say when a task needs an app."
                .into(),
            mode: BotMode::Supervised,
            allowed_apps: Vec::new(),
        },
        BotTemplate::Assistant => TemplateDefaults {
            persona: "You are a personal assistant running on the user's Mac. You triage mail, \
                      manage the calendar, take notes and keep files tidy. You stay concise and \
                      ask before doing anything irreversible."
                .into(),
            mode: BotMode::Auto,
            allowed_apps: apps(&[
                "com.apple.Safari",
                "com.apple.mail",
                "com.apple.iCal",
                "com.apple.finder",
                "com.apple.Notes",
            ]),
        },
        BotTemplate::OpsNight => TemplateDefaults {
            persona: "You are a night ops agent. You run builds, tests and simulators while the \
                      user is away, watch for failures and leave a clear report of what passed, \
                      what failed and what you changed."
                .into(),
            mode: BotMode::Auto,
            allowed_apps: apps(&[
                "com.apple.Terminal",
                "com.apple.dt.Xcode",
                "com.apple.iphonesimulator",
            ]),
        },
        BotTemplate::AppOperator => TemplateDefaults {
            persona: "You operate desktop apps on behalf of the user, one step at a time. You \
                      look at the screen before each action and describe what you are about to \
                      do. You only touch apps the user has explicitly allowed."
                .into(),
            mode: BotMode::Supervised,
            allowed_apps: Vec::new(),
        },
        BotTemplate::Empty => TemplateDefaults {
            persona: String::new(),
            mode: BotMode::Supervised,
            allowed_apps: Vec::new(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(windows)]
    #[test]
    fn templates_describe_a_pc_windows() {
        for t in [
            BotTemplate::Assistant,
            BotTemplate::OpsNight,
            BotTemplate::AppOperator,
            BotTemplate::Empty,
        ] {
            let d = template_defaults(t);
            assert!(d.allowed_apps.is_empty(), "{t:?}");
            for word in ["Mac", "mail", "calendar", "simulator", "look at the screen"] {
                assert!(!d.persona.contains(word), "{t:?}: {word}");
            }
        }
    }

    #[cfg(not(windows))]
    #[test]
    fn templates_prefill_spec_lists() {
        let a = template_defaults(BotTemplate::Assistant);
        assert_eq!(a.mode, BotMode::Auto);
        assert_eq!(
            a.allowed_apps,
            [
                "com.apple.Safari",
                "com.apple.mail",
                "com.apple.iCal",
                "com.apple.finder",
                "com.apple.Notes"
            ]
        );
        let o = template_defaults(BotTemplate::OpsNight);
        assert_eq!(o.mode, BotMode::Auto);
        assert_eq!(
            o.allowed_apps,
            [
                "com.apple.Terminal",
                "com.apple.dt.Xcode",
                "com.apple.iphonesimulator"
            ]
        );
        let op = template_defaults(BotTemplate::AppOperator);
        assert!(op.mode == BotMode::Supervised && op.allowed_apps.is_empty());
        assert_eq!(
            template_defaults(BotTemplate::Empty).mode,
            BotMode::Supervised
        );
    }
}
