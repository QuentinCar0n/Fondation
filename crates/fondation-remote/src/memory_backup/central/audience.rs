//! Who a turn answers (#15). The person's own memories, and the right to write new ones, belong
//! to their own messages: a guest of a shared chat, or somebody who writes to a bot from a
//! channel, gets an agent that knows the project only. What the person did not ask to remember
//! waits for their approval (owner decision 2).

use std::sync::{Arc, OnceLock};

use fondation_memory::Scope;
use fondation_protocol::{QueuedSender, TurnItem, TurnItemKind};
use regex::Regex;

use crate::FondationRuntime;

/// Why a memory tool does not answer in such a turn.
pub const REFUSED: &str = "This message is not from the user: their memories and other chats stay closed, and nothing is saved.";

/// Senders who may not be the person. The daemon cannot tell which allowed person of a channel
/// is the owner, so all of them count.
fn is_outsider(s: &QueuedSender) -> bool {
    s.attribution == "guest"
        || (s.attribution == "agent"
            && s.thread_id.is_none()
            && matches!(s.label.as_deref(), Some("telegram" | "imessage")))
}

/// The messages of the current turn, newest first. The daemon's own messages (a retry, a turn
/// resumed after a restart) speak for the message before them.
fn turn_messages(
    newest_first: impl Iterator<Item = TurnItem>,
) -> Vec<(Option<QueuedSender>, String)> {
    let mut run: Option<String> = None;
    let mut out = Vec::new();
    for item in newest_first {
        if run.as_ref().is_some_and(|r| *r != item.run_id) {
            break;
        }
        let TurnItemKind::UserMessage { sender, text, .. } = item.kind else {
            continue;
        };
        if sender.as_ref().is_some_and(|s| s.attribution == "app") {
            continue;
        }
        run = Some(item.run_id);
        out.push((sender, text));
    }
    out
}

/// The messages of the thread's current turn with who sent them, newest first.
pub(crate) fn current_messages(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
) -> Vec<(Option<QueuedSender>, String)> {
    let mut before = None;
    let pages = std::iter::from_fn(|| {
        let page = rt.store.get_thread_page(thread_id, before, 40).ok()?;
        let mut items = page.items;
        items.sort_by_key(|i| std::cmp::Reverse(i.ordinal));
        before = Some(items.last()?.ordinal);
        Some(items)
    });
    turn_messages(pages.flatten())
}

/// The thread's current turn answers somebody else than the person.
pub fn is_outside_turn(rt: &Arc<FondationRuntime>, thread_id: &str) -> bool {
    current_messages(rt, thread_id)
        .iter()
        .any(|(sender, _)| sender.as_ref().is_some_and(is_outsider))
}

/// A thread another agent or an automation started: its messages carry no sender, and they are
/// not the person's words.
pub fn is_from_agent(rt: &Arc<FondationRuntime>, thread_id: &str) -> bool {
    rt.store
        .load_orchestrator_state()
        .ok()
        .and_then(|st| st.threads.get(thread_id)?.link_origin.clone())
        .is_some_and(|o| o == fondation_orchestrator::DELEGATE_ORIGIN || o == "automation")
}

/// What the person asks about the memory in a turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ask {
    Remember,
    Forget,
}

/// The person's own words in this turn ask for it. Never the words of another agent, of an
/// automation or of a page the agent read.
pub fn person_asks(rt: &Arc<FondationRuntime>, thread_id: &str, ask: Ask) -> bool {
    !is_from_agent(rt, thread_id)
        && current_messages(rt, thread_id)
            .iter()
            .any(|(sender, text)| sender.is_none() && asks(text, ask))
}

/// "Remember that we use pnpm", and not "do you remember the port?".
fn asks(text: &str, ask: Ask) -> bool {
    static RE: OnceLock<[Regex; 4]> = OnceLock::new();
    let [not_remember, remember, not_forget, forget] = RE.get_or_init(|| {
        [
            concat!(
                r"(?i)\b(?:do|did|does) (?:you|we|i|he|she|they) (?:still )?remember",
                r"|\b(?:i|we) (?:still )?(?:do not |don['’]t |did not |didn['’]t |can['’]t |cannot |can )?remember",
                r"|\b(?:do not|don['’]t|never|no need to) (?:remember|memori[sz]e)",
                r"|\b(?:if|as) (?:you|i) remember",
                r"|\bne (?:le |la |les |l['’])?(?:retiens|retenez|m[ée]morise[rz]?) (?:pas|rien)",
                r"|\bje (?:ne )?(?:retiens|m[ée]morise)",
            ),
            concat!(
                r"(?i)\bremember\b|\bmemori[sz]e\b|\b(?:don['’]t|do not|never) forget\b",
                r"|\bkeep (?:this |that |it )?in mind\b|\b(?:your|as a|a new|fondation) memory\b",
                r"|\b(?:save|add|write|commit)\b[^.!?\n]{0,60}\b(?:to (?:the )?memory|memories)\b",
                r"|\bretiens\b|\bretenez\b|\bm[ée]morise[rz]?\b|\bsouviens[- ]toi\b",
                r"|\bsouvenez[- ]vous\b|\brappelle[- ]toi\b|\bn['’]oublie[sz]? (?:pas|jamais)\b",
                r"|\b(?:ta|(?:[çc]a|cela|le|la|les) en) m[ée]moire\b",
            ),
            concat!(
                r"(?i)\b(?:do not|don['’]t|never|i|we)(?: always| often| keep)? forget",
                r"|\bn['’]oublie[sz]? (?:pas|jamais)|\bj['’]oublie",
            ),
            concat!(
                r"(?i)\bforget\b|\boublie[rz]?\b",
                r"|\b(?:delete|remove|drop|erase|clear)\b[^.!?\n]{0,60}\bmemor(?:y|ies)\b",
                r"|\b(?:supprime|efface|retire|enl[èe]ve)[rz]?\b[^.!?\n]{0,60}\b(?:m[ée]moire|souvenirs?)\b",
            ),
        ]
        .map(|p| Regex::new(p).expect("ask regex"))
    });
    let (not, yes) = match ask {
        Ask::Remember => (not_remember, remember),
        Ask::Forget => (not_forget, forget),
    };
    yes.is_match(&not.replace_all(text, " "))
}

/// The scopes such a turn reads: everything but the person's own.
pub fn without_personal(scopes: Vec<String>) -> Vec<String> {
    let user = Scope::User.key();
    scopes.into_iter().filter(|s| *s != user).collect()
}

#[cfg(test)]
mod tests {
    use super::{Ask, asks};

    #[test]
    fn asking_to_remember_or_to_forget_is_told_from_talking_about_it() {
        for t in [
            "Remember that we use pnpm.",
            "Can you remember the staging port: 4100",
            "Don't forget: deploys are on Friday.",
            "Save this to memory.",
            "Update your memory, the port changed.",
            "Retiens que le port est 4100.",
            "Mets ça en mémoire.",
            "N'oublie pas que je préfère le français.",
        ] {
            assert!(asks(t, Ask::Remember), "{t}");
            assert!(!asks(t, Ask::Forget), "{t}");
        }
        for t in [
            "Do you remember the port?",
            "I don't remember the port.",
            "Don't remember this.",
            "Save the file and run the tests.",
            "The app keeps the images in memory, fix it.",
            "Fix the memory leak.",
            "Ne retiens pas ce port.",
            "Le cache reste en mémoire, corrige.",
        ] {
            assert!(!asks(t, Ask::Remember), "{t}");
        }
        for t in [
            "Forget that we use yarn.",
            "Delete the memory about yarn.",
            "Oublie la règle sur main.",
            "Supprime ce souvenir.",
        ] {
            assert!(asks(t, Ask::Forget), "{t}");
        }
        assert!(!asks("I always forget the port.", Ask::Forget));
        assert!(!asks("Remove the file.", Ask::Forget));
    }
}
