//! Questions about the messages of the page.

use std::sync::Arc;

use super::super::item::{Item, Type};
use super::TimelineModel;
use crate::logic::citations::{QuoteSource, has_loosely, places};

fn is_message(i: &&Arc<Item>) -> bool {
    i.is(Type::UserMessage) || i.is(Type::AssistantMessage)
}

#[uniffi::export]
impl TimelineModel {
    /// Ordinal of the last message, 0 without one: what `new_messages` counts from.
    pub fn last_message_ordinal(&self) -> u64 {
        self.with(|s| {
            let messages = s.window.items.iter().filter(is_message);
            messages.map(|i| i.ordinal).max().unwrap_or(0)
        })
    }

    /// "3 new messages": the messages after this ordinal.
    pub fn new_messages(&self, after: u64) -> u32 {
        self.with(|s| {
            let messages = s.window.items.iter().rev().filter(is_message);
            messages.take_while(|i| i.ordinal > after).count() as u32
        })
    }

    /// The message a selected passage comes from. `item_id`: the one the user selected it in, when
    /// the app knows it. None: "Unable to locate quote".
    pub fn quote_source(&self, quote: String, item_id: Option<String>) -> Option<QuoteSource> {
        self.with(|s| {
            let items = &s.window.items;
            let picked = items.iter().rfind(|i| Some(&i.id) == item_id.as_ref());
            let has = |i: &&Arc<Item>| i.text().contains(&quote);
            let loosely = |i: &&Arc<Item>| has_loosely(&quote, i.text());
            let source = picked
                .filter(loosely)
                .or_else(|| items.iter().rfind(has))
                .or_else(|| items.iter().rfind(loosely))?;
            Some(QuoteSource {
                item_id: source.id.clone(),
                places: places(&quote, source.text()),
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::super::super::folds::TimelineFolds;
    use super::super::super::page::TimelineLoad;
    use super::*;
    use crate::logic::timeline::TimelineOptions;

    fn model() -> TimelineModel {
        let item = |n: u64, ty: &str, text: &str| {
            serde_json::json!({"id": format!("i{n}"), "thread_id": "t", "run_id": "r", "ordinal": n,
                "created_at_ms": n, "updated_at_ms": n, "kind": {"type": ty, "text": text}})
        };
        let page = serde_json::json!({"thread": {"id": "t"}, "items": [
            item(1, "user_message", "one two"),
            item(2, "assistant_message", "**two** three, two three"),
            item(3, "reasoning", "x"),
            item(4, "assistant_message", "two three"),
        ]});
        let folds = Arc::new(TimelineFolds::new());
        let m = TimelineModel::new(TimelineOptions::default(), folds);
        m.load(page.to_string(), TimelineLoad::Recent, false)
            .unwrap();
        m
    }

    #[test]
    fn messages_after_the_one_seen() {
        let m = model();
        assert_eq!(m.last_message_ordinal(), 4);
        assert_eq!((m.new_messages(4), m.new_messages(1)), (0, 2));
    }

    #[test]
    fn the_message_the_user_selected_in_comes_first() {
        let m = model();
        let find = |q: &str, id: Option<&str>| m.quote_source(q.into(), id.map(Into::into));
        assert_eq!(find("two three", None).unwrap().item_id, "i4");
        let picked = find("two three", Some("i2")).unwrap();
        assert_eq!((picked.item_id.as_str(), picked.places.len()), ("i2", 1));
        // The passage crosses a mark: the message is known, not the place.
        let marked = find("two three, two", Some("i2")).unwrap();
        assert_eq!((marked.item_id.as_str(), marked.places.len()), ("i2", 0));
        assert_eq!(find("four", Some("i2")), None);
    }
}
