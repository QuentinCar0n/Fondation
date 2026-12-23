//! What the account looks like on this device (`AccountStore.swift`, `AccountCrypto.swift`).

use super::notices::SignedInDevice;

/// What screens ask of the account.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AccountStatus {
    pub is_signed_in: bool,
    /// Another device approved this one: machines and approvals can be read.
    pub is_approved: bool,
    /// Devices that wait for an approval.
    pub pending_device_ids: Vec<String>,
    pub active_device_ids: Vec<String>,
}

/// `session_device_status`: of the stored session, none when signed out.
/// `profile_device_status`: of the profile, once it was read.
#[uniffi::export]
pub fn account_status(
    session_device_status: Option<String>,
    profile_device_status: Option<String>,
    devices: Vec<SignedInDevice>,
) -> AccountStatus {
    let with = |status: &str| {
        let found = devices.iter().filter(|d| d.status == status);
        found.map(|d| d.id.clone()).collect()
    };
    AccountStatus {
        is_signed_in: session_device_status.is_some(),
        is_approved: profile_device_status.or(session_device_status).as_deref() == Some("approved"),
        pending_device_ids: with("pending"),
        active_device_ids: with("approved"),
    }
}

/// A machine added to the account that is not online yet.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AwaitingMachine {
    pub id: String,
    pub name: String,
}

/// The list after a request of a machine was approved.
#[uniffi::export]
pub fn awaiting_after_approval(
    awaiting: Vec<AwaitingMachine>,
    approved: AwaitingMachine,
) -> Vec<AwaitingMachine> {
    let others = awaiting.into_iter().filter(|m| m.id != approved.id);
    others.chain([approved.clone()]).collect()
}

/// The list after a load of the machines: those now online, or asking again, are gone.
#[uniffi::export]
pub fn awaiting_after_load(
    awaiting: Vec<AwaitingMachine>,
    online_ids: Vec<String>,
    request_ids: Vec<String>,
) -> Vec<AwaitingMachine> {
    let still = |m: &AwaitingMachine| !online_ids.contains(&m.id) && !request_ids.contains(&m.id);
    awaiting.into_iter().filter(still).collect()
}

/// Why the account cannot be used although its sign-in is kept: the secure store of the system
/// did not give the identity of the device, or did not take a new one.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AccountBlock {
    /// Not unlocked since the device started.
    Locked,
    AccessDenied,
    /// The identity is there but it is damaged.
    UnreadableIdentity,
    CannotSaveIdentity,
    Other {
        cause: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AccountBlockTexts {
    /// "Account unavailable".
    pub title: String,
    pub explanation: String,
    /// Under the name in the account bar.
    pub short: String,
    /// The cause does not go away by itself: offer a new identity and a new sign-in. Never while
    /// the old one may still be readable later.
    pub allows_start_over: bool,
}

/// `store`: how the system calls its secure store ("keychain" on Apple).
#[uniffi::export]
pub fn account_block_texts(block: AccountBlock, store: String) -> AccountBlockTexts {
    let mut letters = store.chars();
    let name: String = letters
        .next()
        .map(|c| c.to_uppercase().collect::<String>() + letters.as_str())
        .unwrap_or_default();
    let (explanation, short, allows_start_over) = match block {
        AccountBlock::Locked => (
            format!("The {store} is locked. Your account comes back once this device is unlocked."),
            format!("{name} locked"),
            false,
        ),
        AccountBlock::AccessDenied => (
            format!("The {store} refused access to your account. Your sign-in is kept: try again."),
            format!("{name} access denied"),
            false,
        ),
        AccountBlock::UnreadableIdentity => (
            "The saved device identity cannot be read. Start over to sign in again on this device."
                .into(),
            "Identity unreadable".into(),
            true,
        ),
        AccountBlock::CannotSaveIdentity => (
            format!("The {store} did not accept a new device identity. Try again."),
            format!("{name} error"),
            false,
        ),
        AccountBlock::Other { cause } => (
            format!("The {store} could not be read ({cause}). Your sign-in is kept: try again."),
            format!("{name} error"),
            false,
        ),
    };
    AccountBlockTexts {
        title: "Account unavailable".into(),
        explanation,
        short,
        allows_start_over,
    }
}

/// Wait before the secure store is read again: 2, 5, 15 and 30 s, then every minute. The app also
/// reads it when it comes to the front.
#[uniffi::export]
pub fn account_block_retry_ms(attempt: u32) -> u64 {
    match attempt {
        0 => 2_000,
        1 => 5_000,
        2 => 15_000,
        3 => 30_000,
        _ => 60_000,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_profile_says_more_than_the_session() {
        let device = |id: &str, status: &str| SignedInDevice {
            id: id.into(),
            name: id.into(),
            status: status.into(),
            is_current: false,
        };
        let status = |session: Option<&str>, profile: Option<&str>| {
            let list = vec![
                device("a", "approved"),
                device("p", "pending"),
                device("r", "revoked"),
            ];
            account_status(session.map(Into::into), profile.map(Into::into), list)
        };
        let s = status(Some("pending"), Some("approved"));
        assert!(s.is_signed_in && s.is_approved);
        assert_eq!(
            (s.pending_device_ids, s.active_device_ids),
            (vec!["p".into()], vec!["a".into()])
        );
        assert!(status(Some("approved"), None).is_approved);
        assert!(!status(Some("approved"), Some("pending")).is_approved);
        assert!(!status(None, None).is_signed_in);
    }

    #[test]
    fn an_added_machine_waits_until_it_is_online() {
        let machine = |id: &str, name: &str| AwaitingMachine {
            id: id.into(),
            name: name.into(),
        };
        let list = awaiting_after_approval(
            vec![machine("a", "old"), machine("b", "B")],
            machine("a", "A"),
        );
        assert_eq!(list, [machine("b", "B"), machine("a", "A")]);
        let left = awaiting_after_load(list.clone(), vec!["a".into()], vec![]);
        assert_eq!(left, [machine("b", "B")]);
        assert!(awaiting_after_load(list, vec!["a".into()], vec!["b".into()]).is_empty());
    }

    #[test]
    fn a_block_keeps_the_sign_in() {
        let texts = |b| account_block_texts(b, "keychain".into());
        let locked = texts(AccountBlock::Locked);
        assert_eq!(locked.title, "Account unavailable");
        assert_eq!(locked.short, "Keychain locked");
        assert!(locked.explanation.starts_with("The keychain is locked."));
        assert!(!locked.allows_start_over);
        assert!(texts(AccountBlock::UnreadableIdentity).allows_start_over);
        let other = texts(AccountBlock::Other { cause: "x".into() });
        assert_eq!(
            other.explanation,
            "The keychain could not be read (x). Your sign-in is kept: try again."
        );
        let waits: Vec<u64> = (0..6).map(account_block_retry_ms).collect();
        assert_eq!(waits, [2_000, 5_000, 15_000, 30_000, 60_000, 60_000]);
    }
}
