//! What is read aloud of a message (`VoiceNarrator.withoutCodeBlocks`).

/// The text to read, without its code blocks when the setting `pref.readAloud.skipCode` says so. None:
/// "There is nothing to read in this reply."
#[uniffi::export]
pub fn read_aloud_text(text: String, skip_code: bool) -> Option<String> {
    let shown = if skip_code { without_code(&text) } else { text };
    (!shown.trim().is_empty()).then_some(shown)
}

fn without_code(text: &str) -> String {
    let mut inside = false;
    let mut kept = Vec::new();
    for line in text.split('\n') {
        if line.trim().starts_with("```") {
            inside = !inside;
        } else if !inside {
            kept.push(line);
        }
    }
    kept.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn code_blocks_are_not_read() {
        let text = "Before\n```rust\nfn main() {}\n```\nAfter";
        let read = |t: &str, skip| read_aloud_text(t.into(), skip);
        assert_eq!(read(text, true).as_deref(), Some("Before\nAfter"));
        assert_eq!(read(text, false).as_deref(), Some(text));
        assert_eq!(read("```\ncode\n```", true), None);
        assert_eq!(read(" \n", false), None);
    }
}
