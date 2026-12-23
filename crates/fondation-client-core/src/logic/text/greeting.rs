//! The line of the new chat screen (`MobileGreeting`).

fn first_word(s: &str) -> Option<String> {
    s.split_whitespace().next().map(Into::into)
}

/// First name of the user: from the account, else from a device called "Alex's phone".
#[uniffi::export]
pub fn greeting_first_name(account_name: Option<String>, device_name: String) -> Option<String> {
    account_name.as_deref().and_then(first_word).or_else(|| {
        ["\u{2019}s ", "'s "]
            .iter()
            .find_map(|m| first_word(&device_name[..device_name.find(m)?]))
    })
}

/// Steady within the hour. One hour in three greets by name when there is one. `day_of_year`
/// starts at 1.
#[uniffi::export]
pub fn new_chat_greeting(day_of_year: u32, hour: u32, first_name: Option<String>) -> String {
    let seed = day_of_year * 24 + hour;
    if let Some(name) = first_name.filter(|_| seed.is_multiple_of(3)) {
        let phrase = match hour {
            5..12 => "Good morning",
            12..18 => "Good afternoon",
            _ => "Good evening",
        };
        return format!("{phrase}, {name}");
    }
    let pool = match hour {
        5..12 => [
            "What shall we build?",
            "Where shall we begin?",
            "Fresh start, fresh branch",
        ],
        12..18 => [
            "What are we making?",
            "Pick up where you left off",
            "What's next on the list?",
        ],
        18..22 => [
            "Ready when you are",
            "What's on your mind?",
            "A calm evening to build",
        ],
        _ => [
            "Quiet night for shipping",
            "Still at it?",
            "One more thing?",
        ],
    };
    pool[seed as usize % pool.len()].into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_name_comes_from_the_account_then_the_device() {
        let name = |a: Option<&str>, d: &str| greeting_first_name(a.map(Into::into), d.into());
        assert_eq!(name(Some("Alex Martin"), "x").as_deref(), Some("Alex"));
        assert_eq!(name(Some(" "), "Sam's phone").as_deref(), Some("Sam"));
        assert_eq!(name(None, "Sam\u{2019}s phone").as_deref(), Some("Sam"));
        assert_eq!(name(None, "Pixel 9"), None);
    }

    #[test]
    fn one_hour_in_three_greets_by_name() {
        let text = |h, n: Option<&str>| new_chat_greeting(1, h, n.map(Into::into));
        assert_eq!(text(9, Some("Alex")), "Good morning, Alex");
        assert_eq!(text(9, None), "What shall we build?");
        assert_eq!(text(10, Some("Alex")), "Where shall we begin?");
        assert_eq!(text(18, Some("Alex")), "Good evening, Alex");
        assert_eq!(text(23, Some("Alex")), "One more thing?");
        assert_eq!(text(2, None), "One more thing?");
    }
}
