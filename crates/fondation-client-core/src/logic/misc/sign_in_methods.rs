//! How a sign-in method of the account is named (`AccountProviderStyle.swift`).

/// The row of a method linked to the account.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SignInMethodRow {
    pub name: String,
    /// Which account it is. None for the e-mail that the header already shows.
    pub detail: Option<String>,
    /// Second line: why an Apple address looks odd.
    pub note: Option<String>,
}

/// "E-mail", "Apple", "GitHub", "Passkey". The mark is the app's: only real brand marks.
#[uniffi::export]
pub fn sign_in_method_name(provider: String) -> String {
    match provider.as_str() {
        "email" => "E-mail".into(),
        "github" => "GitHub".into(),
        // `capitalized`: each word starts with a capital.
        other => {
            let mut out = String::new();
            let mut start = true;
            for c in other.chars() {
                if start {
                    out.extend(c.to_uppercase());
                } else {
                    out.extend(c.to_lowercase());
                }
                start = !(c.is_alphanumeric() || c == '\'');
            }
            out
        }
    }
}

/// `label` and `email`: of the identity. `account_email`: the address of the header.
#[uniffi::export]
pub fn sign_in_method_row(
    provider: String,
    label: String,
    email: Option<String>,
    account_email: String,
) -> SignInMethodRow {
    let email = email.unwrap_or_default();
    let label = if label.is_empty() {
        email.clone()
    } else {
        label
    };
    let detail = match provider.as_str() {
        // The label is "Apple ID" when Apple gave no address.
        "apple" if !email.is_empty() => email.clone(),
        "email" if label.to_lowercase() == account_email.to_lowercase() => String::new(),
        _ => label,
    };
    let relay = email.to_lowercase().ends_with("@privaterelay.appleid.com");
    SignInMethodRow {
        name: sign_in_method_name(provider.clone()),
        detail: Some(detail).filter(|d| !d.is_empty()),
        note: (provider == "apple" && relay).then(|| "Hide My Email address".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ME: &str = "person@example.test";
    fn row(provider: &str, label: &str, email: Option<&str>, account: &str) -> SignInMethodRow {
        sign_in_method_row(
            provider.into(),
            label.into(),
            email.map(Into::into),
            account.into(),
        )
    }

    #[test]
    fn names() {
        let n = |p: &str| sign_in_method_name(p.into());
        assert_eq!(n("github"), "GitHub");
        assert_eq!(n("email"), "E-mail");
        assert_eq!(n("passkey"), "Passkey");
        assert_eq!(n("my idp"), "My Idp");
    }

    #[test]
    fn apple_row_always_shows_its_address() {
        let same = row("apple", ME, Some(ME), ME);
        assert_eq!((same.detail.as_deref(), same.note), (Some(ME), None));
        let x = "x1@privaterelay.appleid.com";
        let relay = row("apple", x, Some(x), ME);
        assert_eq!(relay.detail.as_deref(), Some(x));
        assert_eq!(relay.note.as_deref(), Some("Hide My Email address"));
        let none = row("apple", "Apple ID", None, ME);
        assert_eq!(none.detail.as_deref(), Some("Apple ID"));
    }

    #[test]
    fn email_row_does_not_repeat_the_header_address() {
        let e = |account: &str| row("email", "Person@Example.test", Some(ME), account).detail;
        assert_eq!(e(ME), None);
        assert_eq!(
            e("other@example.test").as_deref(),
            Some("Person@Example.test")
        );
    }
}
