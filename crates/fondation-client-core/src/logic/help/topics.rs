//! Short answers to the first questions (`HelpTopics.swift`). The full pages are in `docs/help/`:
//! keep both in step.

use crate::logic::diagnostics::support::support_urls;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HelpTopic {
    pub id: String,
    pub title: String,
    /// SF Symbol of the Apple apps: map it to the app's own drawing.
    pub symbol: String,
    /// Each may use inline Markdown.
    pub paragraphs: Vec<String>,
    /// Page of the online help; none while it is not published.
    pub online_url: Option<String>,
}

struct Topic {
    id: &'static str,
    title: &'static str,
    symbol: &'static str,
    page: &'static str,
    paragraphs: &'static [&'static str],
}

const TOPICS: [Topic; 5] = [
    Topic {
        id: "getting-started",
        title: "Getting started",
        symbol: "flag",
        page: "getting-started",
        paragraphs: &[
            "Fondation runs your coding agents (Claude Code, Codex and others) on your Mac and keeps every chat, change and approval there.",
            "**1. Install an agent.** In the welcome guide, choose **Set up** next to Claude Code or Codex. You can also run the install command in Terminal, for example `npm install -g @anthropic-ai/claude-code` or `npm install -g @openai/codex`.",
            "**2. Sign in.** Choose **Sign in** next to the agent. Fondation uses your own Claude or ChatGPT account; it never sees your password.",
            "**3. Add a project.** Choose the folder the agent should work in.",
            "**4. Start a chat.** Type what you want done and press Return. Fondation asks before the agent does anything risky, unless you change the autonomy level.",
            "You can open the guide again at any time from **Help > Welcome** on the Mac.",
        ],
    },
    Topic {
        id: "pairing",
        title: "Pair your iPhone",
        symbol: "iphone",
        page: "pairing",
        paragraphs: &[
            "Your iPhone talks to your Mac. Nothing runs on the phone itself.",
            "**On the Mac:** open **Settings > About > Mobile app** and click **iPhone and iPad**, or open the **Phone** step of the welcome guide. A QR code appears.",
            "**On the iPhone:** open Fondation, tap **Pair this iPhone**, then **Scan the code on your Mac**. If the Mac asks you to approve the device, check that both screens show the same code.",
            "Away from home, sign in to **Fondation Connect** on both devices, or use Tailscale, to reach the Mac from anywhere.",
        ],
    },
    Topic {
        id: "bots",
        title: "Bots",
        symbol: "cpu",
        page: "bots",
        paragraphs: &[
            "A bot is an agent that keeps running: it has its own memory, can answer on Telegram or iMessage, and can work on a schedule.",
            "Create one with **File > New Bot…** on the Mac. Each bot shows what it did today, what it is doing on screen, and asks before risky actions.",
            "Stop every bot at once with **Bots > Stop All Bots** or the stop shortcut in Settings.",
        ],
    },
    Topic {
        id: "connection",
        title: "Connection problems",
        symbol: "wifi.exclamationmark",
        page: "troubleshooting-connection",
        paragraphs: &[
            "**The Mac shows \"Fondation service is not running\".** Choose **Restart** in the welcome guide or in **Settings > Maintenance**. If it keeps stopping, use **Help > Report a Problem** so we get the logs.",
            "**The iPhone says the Mac is offline.** Check that the Mac is awake and Fondation is open, then that both devices are on the same network, signed in to Fondation Connect, or on Tailscale. Turn on **Keep reachable** on the Mac so it answers with the app closed.",
            "**\"Pair this device again\".** The Mac removed this phone. Scan a new code from the Mac.",
            "**An agent says it is not signed in.** Run its sign-in again from **Settings > AI providers** on the Mac.",
        ],
    },
    Topic {
        id: "privacy",
        title: "Your data",
        symbol: "lock",
        page: "privacy",
        paragraphs: &[
            "Chats, code, diffs and terminals stay on your Mac, in a local database. Fondation sends no analytics.",
            "Your agents send your prompts and the code they read to their own provider (Anthropic for Claude Code, OpenAI for Codex), under your account with them.",
            "Fondation Connect relays encrypted traffic between your devices; the relay cannot read it.",
            "A problem report is only sent if you send it yourself. Its diagnostics zip removes tokens, keys, passwords, email addresses and your user name first.",
        ],
    },
];

/// In the order of the list.
#[uniffi::export]
pub fn help_topics() -> Vec<HelpTopic> {
    let help = support_urls().help;
    TOPICS
        .iter()
        .map(|t| HelpTopic {
            id: t.id.into(),
            title: t.title.into(),
            symbol: t.symbol.into(),
            paragraphs: t.paragraphs.iter().map(|p| p.to_string()).collect(),
            online_url: help.as_ref().map(|h| format!("{h}/{}", t.page)),
        })
        .collect()
}

/// The same topics on a phone that is not an iPhone. "iPhone and iPad" stays: it is a button of
/// the Mac app.
#[uniffi::export]
pub fn help_topics_for_phone() -> Vec<HelpTopic> {
    const BUTTON: &str = "iPhone and iPad";
    let word = |s: &str| {
        s.split(BUTTON)
            .map(|part| part.replace("iPhone", "phone"))
            .collect::<Vec<_>>()
            .join(BUTTON)
    };
    let mut topics = help_topics();
    for t in &mut topics {
        t.title = word(&t.title);
        t.paragraphs = t.paragraphs.iter().map(|p| word(p)).collect();
    }
    topics
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn help_topics_cover_the_docs_pages() {
        let folder = concat!(env!("CARGO_MANIFEST_DIR"), "/../../docs/help");
        let docs: HashSet<String> = std::fs::read_dir(folder)
            .unwrap()
            .map(|f| f.unwrap().file_name().to_string_lossy().into_owned())
            .filter_map(|f| f.strip_suffix(".md").map(Into::into))
            .filter(|f| f != "README")
            .collect();
        let pages: HashSet<String> = TOPICS.iter().map(|t| t.page.to_string()).collect();
        assert_eq!(pages, docs);
        let topics = help_topics();
        let ids: HashSet<_> = topics.iter().map(|t| &t.id).collect();
        assert_eq!(ids.len(), 5);
        assert!(topics.iter().all(|t| !t.paragraphs.is_empty()));
        // The site is not there yet: no dead link.
        assert!(topics.iter().all(|t| t.online_url.is_none()));
    }

    #[test]
    fn another_phone_is_not_called_an_iphone() {
        let topics = help_topics_for_phone();
        assert_eq!(topics[1].title, "Pair your phone");
        assert_eq!(
            topics[1].paragraphs[0],
            "Your phone talks to your Mac. Nothing runs on the phone itself."
        );
        assert!(topics[1].paragraphs[1].contains("**iPhone and iPad**"));
        let all: String = topics.iter().flat_map(|t| t.paragraphs.clone()).collect();
        assert_eq!(all.matches("iPhone").count(), 1);
    }
}
