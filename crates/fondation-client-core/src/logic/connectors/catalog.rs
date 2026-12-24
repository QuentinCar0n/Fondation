//! What each connector is, in the words of its page.

use super::mail;
use crate::logic::machine_words::words;

/// In the order of the list.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum ConnectorKind {
    /// Apple Mail, on the machine.
    Email,
    Calendar,
    Contacts,
    Reminders,
    Passwords,
    Health,
    Finances,
    Location,
}

pub(crate) const KINDS: [ConnectorKind; 8] = [
    ConnectorKind::Email,
    ConnectorKind::Calendar,
    ConnectorKind::Contacts,
    ConnectorKind::Reminders,
    ConnectorKind::Passwords,
    ConnectorKind::Health,
    ConnectorKind::Finances,
    ConnectorKind::Location,
];

impl ConnectorKind {
    pub(crate) fn wire(self) -> &'static str {
        match self {
            Self::Email => "email",
            Self::Calendar => "calendar",
            Self::Contacts => "contacts",
            Self::Reminders => "reminders",
            Self::Passwords => "passwords",
            Self::Health => "health",
            Self::Finances => "finances",
            Self::Location => "location",
        }
    }

    pub(crate) fn from_wire(s: &str) -> Option<Self> {
        KINDS.into_iter().find(|k| k.wire() == s)
    }

    pub(crate) fn title(self) -> &'static str {
        match self {
            Self::Email => "Apple Mail",
            Self::Calendar => "Calendar",
            Self::Contacts => "Contacts",
            Self::Reminders => "Reminders",
            Self::Passwords => "Passwords",
            Self::Health => "Health",
            Self::Finances => "Finances",
            Self::Location => "Location",
        }
    }

    /// Tools of the agents, on the server `fondation-device`.
    pub(crate) fn tools(self) -> &'static [&'static str] {
        match self {
            Self::Email => &mail::TOOLS,
            Self::Calendar => &["calendar_events"],
            Self::Contacts => &["contacts_search"],
            Self::Reminders => &["reminders_list"],
            Self::Passwords => &[
                "secret_list",
                "secret_get",
                "onepassword_list",
                "onepassword_get",
            ],
            Self::Health => &["health_summary"],
            Self::Finances => &[],
            Self::Location => &["location_current"],
        }
    }
}

/// The page of a connector.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConnectorInfo {
    pub kind: ConnectorKind,
    pub title: String,
    /// SF Symbol of the Apple apps: map it to the app's own drawing.
    pub symbol: String,
    /// 0xRRGGBB.
    pub tint: u32,
    pub explanation: String,
    /// What agents can read.
    pub agent_reads: Vec<String>,
    pub tools: Vec<String>,
}

#[uniffi::export]
pub fn connector_catalog() -> Vec<ConnectorInfo> {
    KINDS.map(info).into()
}

fn info(kind: ConnectorKind) -> ConnectorInfo {
    use ConnectorKind::*;
    let (symbol, tint, explanation, reads): (_, _, _, &[&str]) = match kind {
        Email => (
            "envelope.fill",
            0x1F8BFF,
            "Let agents search and read your Apple Mail on this Mac, and send email after you allow each message in the chat. Fondation Computer Helper reads Mail with Full Disk Access; nothing leaves this Mac but what you send.",
            &mail::AGENT_READS,
        ),
        Calendar => (
            "calendar",
            0xFF3B30,
            "Let agents see your events to plan work, find free time or prepare a meeting. Only the calendars you choose are shared.",
            &[
                "Event title, start and end, all-day flag",
                "Event location and calendar name",
                "Not notes, attendees or attachments",
            ],
        ),
        Contacts => (
            "person.crop.circle.fill",
            0x8E8E93,
            "Let agents look up a person by name, email or phone. Each search asks you first, unless you allow it for a thread.",
            &[
                "Name and organization",
                "Email addresses and phone numbers, if you allow them",
                "Not addresses, birthdays, notes or photos",
            ],
        ),
        Reminders => (
            "checklist",
            0xFF9500,
            "Let agents read your reminders and lists to plan tasks.",
            &[
                "Reminder title, due date, priority and list",
                "Completed reminders only when asked",
                "Not notes or attachments",
            ],
        ),
        Passwords => (
            "key.fill",
            0x5E5CE6,
            "Let agents use credentials from the Fondation vault, OnePass and 1Password. Each source has its own switch, and every secret value asks you first. Your iCloud Keychain passwords are never shared.",
            &[
                "Secret and item names, never values in a list",
                "A value only after you approve that use (in Fondation, or in OnePass for OnePass), delivered as a private file or a one-use reference, never shown in the chat",
            ],
        ),
        Health => (
            "heart.fill",
            0xFF2D55,
            "Let agents read a daily summary of the health types you choose. Each read asks you first, unless you allow it for a thread.",
            &[
                "Daily steps, sleep hours, heart rate and workouts for the types you choose",
                "Not clinical records or other types",
            ],
        ),
        Finances => (
            "creditcard.fill",
            0x30B05A,
            "Let agents read account balances and transactions from Apple Wallet with FinanceKit.",
            &["Nothing until FinanceKit is available"],
        ),
        Location => (
            "location.fill",
            0x0A84FF,
            "Let agents know where you are when they ask, approximately or precisely. Only while Fondation is open.",
            &[
                "Latitude and longitude, rounded to about 1 km when Approximate",
                "Not your location history",
            ],
        ),
    };
    ConnectorInfo {
        kind,
        title: kind.title().into(),
        symbol: symbol.into(),
        tint,
        explanation: words(explanation),
        agent_reads: reads.iter().map(|s| s.to_string()).collect(),
        tools: kind.tools().iter().map(|s| s.to_string()).collect(),
    }
}

/// Health data an agent may get.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectorHealthType {
    Steps,
    Sleep,
    HeartRate,
    Workouts,
}

pub(crate) const HEALTH_TYPES: [ConnectorHealthType; 4] = [
    ConnectorHealthType::Steps,
    ConnectorHealthType::Sleep,
    ConnectorHealthType::HeartRate,
    ConnectorHealthType::Workouts,
];

impl ConnectorHealthType {
    pub(crate) fn wire(self) -> &'static str {
        match self {
            Self::Steps => "steps",
            Self::Sleep => "sleep",
            Self::HeartRate => "heart_rate",
            Self::Workouts => "workouts",
        }
    }

    pub(crate) fn from_wire(s: &str) -> Option<Self> {
        HEALTH_TYPES.into_iter().find(|t| t.wire() == s)
    }
}

#[uniffi::export]
pub fn connector_health_type_title(health_type: ConnectorHealthType) -> String {
    match health_type {
        ConnectorHealthType::Steps => "Steps",
        ConnectorHealthType::Sleep => "Sleep",
        ConnectorHealthType::HeartRate => "Heart rate",
        ConnectorHealthType::Workouts => "Workouts",
    }
    .into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mail_copy_names_the_tools() {
        let mail = info(ConnectorKind::Email);
        assert_eq!(mail.title, "Apple Mail");
        assert_eq!(
            mail.tools,
            ["mail_accounts", "mail_search", "mail_read", "mail_send"]
        );
        assert!(mail.agent_reads.iter().any(|r| r.contains("approval card")));
    }

    /// Written from `DeviceConnectorKind`.
    #[test]
    fn the_catalog_is_in_order_and_kinds_come_back() {
        let titles: Vec<_> = connector_catalog().into_iter().map(|i| i.title).collect();
        assert_eq!(titles[0], "Apple Mail");
        assert_eq!(titles[7], "Location");
        for k in KINDS {
            assert_eq!(ConnectorKind::from_wire(k.wire()), Some(k));
        }
        for t in HEALTH_TYPES {
            assert_eq!(ConnectorHealthType::from_wire(t.wire()), Some(t));
        }
        assert_eq!(ConnectorKind::from_wire("photos"), None);
    }
}
