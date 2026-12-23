//! "New device signed in": devices approved on the account since the last visit, said once
//! (`AccountAPI.swift`, `AccountNewDeviceNotice`).

use std::collections::HashSet;

/// A device of the account, as far as this notice needs it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SignedInDevice {
    pub id: String,
    pub name: String,
    /// approved, pending, denied, revoked.
    pub status: String,
    pub is_current: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NewDeviceNotice {
    pub title: String,
    pub message: String,
    /// Add them to the ones seen when the notice was shown.
    pub device_ids: Vec<String>,
}

/// `seen`: the ids said already, none on the first launch (nothing is said then: store every id).
/// `hosts`: names of the machines of the account.
#[uniffi::export]
pub fn new_device_notice(
    devices: Vec<SignedInDevice>,
    seen: Option<Vec<String>>,
    hosts: Vec<String>,
) -> Option<NewDeviceNotice> {
    let seen: HashSet<String> = seen?.into_iter().collect();
    let new: Vec<SignedInDevice> = devices
        .into_iter()
        .filter(|d| d.status == "approved" && !d.is_current && !seen.contains(&d.id))
        .collect();
    let (who, them, they) = match new.as_slice() {
        [] => return None,
        [one] => (one.name.clone(), "it", "It"),
        many => (format!("{} devices", many.len()), "them", "They"),
    };
    let place = if hosts.len() == 1 {
        "that computer"
    } else {
        "each computer"
    };
    Some(NewDeviceNotice {
        title: match hosts.as_slice() {
            [host] => format!("New device signed in to {host}"),
            _ => format!("New device signed in to {} environments", hosts.len()),
        },
        message: format!(
            "{who} connected through Fondation Connect. If this was not you, revoke {them} in \
             Settings → Fondation Account. {they} can reach {place}."
        ),
        device_ids: new.into_iter().map(|d| d.id).collect(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_new_approved_devices_are_said() {
        let device = |id: &str, status: &str, is_current| SignedInDevice {
            id: id.into(),
            name: format!("Phone {id}"),
            status: status.into(),
            is_current,
        };
        let list = vec![
            device("1", "approved", false),
            device("2", "approved", false),
            device("3", "pending", false),
            device("4", "approved", true),
        ];
        let notice = |seen: Option<&[&str]>, hosts: &[&str]| {
            let texts = |l: &[&str]| l.iter().map(|s| s.to_string()).collect::<Vec<_>>();
            new_device_notice(list.clone(), seen.map(texts), texts(hosts))
        };
        assert_eq!(notice(None, &["Studio"]), None);
        assert_eq!(notice(Some(&["1", "2"]), &["Studio"]), None);
        let one = notice(Some(&["1"]), &["Studio"]).unwrap();
        assert_eq!(one.title, "New device signed in to Studio");
        assert_eq!(
            one.message,
            "Phone 2 connected through Fondation Connect. If this was not you, revoke it in \
             Settings → Fondation Account. It can reach that computer."
        );
        assert_eq!(one.device_ids, ["2"]);
        let two = notice(Some(&[]), &["a", "b"]).unwrap();
        assert_eq!(two.title, "New device signed in to 2 environments");
        assert_eq!(
            two.message,
            "2 devices connected through Fondation Connect. If this was not you, revoke them in \
             Settings → Fondation Account. They can reach each computer."
        );
    }
}
