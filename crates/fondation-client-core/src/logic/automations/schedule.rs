//! Where a scheduled task sends its runs (`ScheduleDestination.swift`): the key `destination` of
//! `schedule.<id>.options`. A bot gets them in its inbox instead of a thread.

use serde_json::{Map, Value, json};

use crate::logic::swift;

/// The bot that gets the runs; none when they go to a thread.
#[uniffi::export]
pub fn schedule_bot(options_json: String) -> Option<String> {
    let o = swift::json_object(&options_json)?;
    let d = o.get("destination")?.as_object()?;
    let bot = swift::str_of(d, "botId")?;
    (swift::str_of(d, "kind") == Some("bot")).then(|| bot.into())
}

/// The options with another destination, every other key kept. None: the runs go to a thread.
#[uniffi::export]
pub fn schedule_options_with_bot(options_json: String, bot_id: Option<String>) -> String {
    let mut o: Map<String, Value> = swift::json_object(&options_json).unwrap_or_default();
    match bot_id {
        Some(id) => o.insert("destination".into(), json!({ "kind": "bot", "botId": id })),
        None => o.remove("destination"),
    };
    Value::Object(o).to_string()
}
