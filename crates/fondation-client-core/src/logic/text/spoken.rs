//! What a voice reads of a reply (`VoiceController.withoutCodeBlocks`, `ReadAloudMessageButton`).

use crate::logic::swift_text::{trim, trim_lines};

/// The text to read aloud; none when nothing is left: "There is nothing to read in this reply."
/// `skip_code`: the setting "Skip code blocks", on by default.
#[uniffi::export]
pub fn spoken_reply(text: String, skip_code: bool) -> Option<String> {
    let spoken = if skip_code { without_code(&text) } else { text };
    (!trim_lines(&spoken).is_empty()).then_some(spoken)
}

fn without_code(text: &str) -> String {
    let mut inside = false;
    let kept = text.split('\n').filter(|line| {
        let fence = trim(line).starts_with("```");
        inside ^= fence;
        !fence && !inside
    });
    kept.collect::<Vec<_>>().join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn code_is_left_out_unless_asked() {
        let text = "Run this:\n```sh\nls\n```\nThen look.";
        assert_eq!(
            spoken_reply(text.into(), true).as_deref(),
            Some("Run this:\nThen look.")
        );
        assert_eq!(spoken_reply(text.into(), false).as_deref(), Some(text));
        assert_eq!(spoken_reply("```\nls\n```\n".into(), true), None);
        assert_eq!(
            spoken_reply("open\n  ```\nls".into(), true).as_deref(),
            Some("open")
        );
    }
}
