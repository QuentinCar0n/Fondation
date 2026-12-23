//! What this device shares, kept on it, and the state of each connector.

use std::collections::HashMap;

use serde_json::{Map, Value, json};

use super::catalog::{
    ConnectorHealthType, ConnectorKind, HEALTH_TYPES, connector_health_type_title,
};
use crate::logic::fields::Fields;
use crate::logic::state::{DeviceState, StateError};

const SETTINGS: &str = "fondation.deviceConnectors.settings.v1";
const DEVICE_ID: &str = "fondation.deviceConnectors.deviceID";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConnectorSettings {
    pub enabled: bool,
    /// Ids of the calendars shared; none for all.
    pub calendar_ids: Option<Vec<String>>,
    pub reminder_list_ids: Option<Vec<String>>,
    /// The exact place, which the user approves at each read.
    pub precise: bool,
    pub contact_emails: bool,
    pub contact_phones: bool,
    pub health_types: Vec<ConnectorHealthType>,
    /// The system does not say whether health data may be read: true after the first question.
    pub health_requested: bool,
}

impl Default for ConnectorSettings {
    fn default() -> Self {
        ConnectorSettings {
            enabled: false,
            calendar_ids: None,
            reminder_list_ids: None,
            precise: false,
            contact_emails: true,
            contact_phones: true,
            health_types: HEALTH_TYPES.into(),
            health_requested: false,
        }
    }
}

impl ConnectorSettings {
    /// Missing fields have their default.
    fn read(f: Fields) -> Self {
        let d = Self::default();
        ConnectorSettings {
            enabled: f.flag("enabled").unwrap_or(d.enabled),
            calendar_ids: f.texts("calendarIDs"),
            reminder_list_ids: f.texts("reminderListIDs"),
            precise: f.flag("precise").unwrap_or(d.precise),
            contact_emails: f.flag("contactEmails").unwrap_or(d.contact_emails),
            contact_phones: f.flag("contactPhones").unwrap_or(d.contact_phones),
            health_types: f.texts("healthTypes").map_or(d.health_types, |t| {
                t.iter()
                    .filter_map(|t| ConnectorHealthType::from_wire(t))
                    .collect()
            }),
            health_requested: f.flag("healthRequested").unwrap_or(d.health_requested),
        }
    }

    fn json(&self) -> Value {
        let mut o = json!({"enabled": self.enabled, "precise": self.precise,
            "contactEmails": self.contact_emails, "contactPhones": self.contact_phones,
            "healthTypes": self.health_types.iter().map(|t| t.wire()).collect::<Vec<_>>(),
            "healthRequested": self.health_requested});
        if let Some(ids) = &self.calendar_ids {
            o["calendarIDs"] = ids.clone().into();
        }
        if let Some(ids) = &self.reminder_list_ids {
            o["reminderListIDs"] = ids.clone().into();
        }
        o
    }

    /// What is shared, for the machine's list.
    pub(crate) fn scope(&self, kind: ConnectorKind) -> Option<String> {
        let count = |ids: &Option<Vec<String>>, what: &str| match ids {
            Some(ids) => format!("{} {what}", ids.len()),
            None => format!("All {what}"),
        };
        Some(match kind {
            ConnectorKind::Calendar => count(&self.calendar_ids, "calendars"),
            ConnectorKind::Reminders => count(&self.reminder_list_ids, "lists"),
            ConnectorKind::Location if self.precise => "Precise".into(),
            ConnectorKind::Location => "Approximate".into(),
            ConnectorKind::Contacts => {
                let mut parts = vec!["names"];
                if self.contact_emails {
                    parts.push("emails");
                }
                if self.contact_phones {
                    parts.push("phones");
                }
                parts.join(", ")
            }
            ConnectorKind::Health => self
                .health_types
                .iter()
                .map(|t| connector_health_type_title(*t))
                .collect::<Vec<_>>()
                .join(", "),
            _ => return None,
        })
    }
}

pub(crate) type AllSettings = HashMap<ConnectorKind, ConnectorSettings>;

pub(crate) fn load(state: &DeviceState) -> AllSettings {
    let Some(Value::Object(o)) = state.pref(SETTINGS) else {
        return HashMap::new();
    };
    o.iter()
        .filter_map(|(k, v)| {
            Some((
                ConnectorKind::from_wire(k)?,
                ConnectorSettings::read(Fields::of(v)?),
            ))
        })
        .collect()
}

pub(crate) fn save(state: &DeviceState, all: &AllSettings) -> Result<(), StateError> {
    let o: Map<String, Value> = all
        .iter()
        .map(|(k, s)| (k.wire().to_string(), s.json()))
        .collect();
    state.set_pref(SETTINGS, Value::Object(o))
}

/// The name of this device on the channel, made once.
pub(crate) fn device_id(state: &DeviceState) -> Result<String, StateError> {
    if let Some(id) = state.pref_str(DEVICE_ID) {
        return Ok(id);
    }
    let id = format!("dev_{}", uuid::Uuid::new_v4().simple());
    state.set_pref(DEVICE_ID, id.clone().into())?;
    Ok(id)
}

/// Whether the connector can exist here.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectorAvailability {
    Available,
    Unavailable { reason: String },
    ComingSoon { reason: String },
}

/// What the system says of its data.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectorAuthorization {
    NotDetermined,
    Denied,
    Authorized,
}

/// The right side of a row.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectorStatus {
    Connect,
    SetUp,
    Connected,
    Items { count: u32 },
    NotAllowed,
    Unavailable { reason: String },
    ComingSoon { reason: String },
    Off,
}

impl ConnectorStatus {
    /// For the machine: only `connected` shows the tools to the agents.
    pub(crate) fn wire(&self) -> &'static str {
        match self {
            Self::Connected | Self::Items { .. } => "connected",
            Self::NotAllowed => "denied",
            Self::Unavailable { .. } => "unavailable",
            Self::ComingSoon { .. } => "coming_soon",
            Self::Connect | Self::SetUp => "needs_permission",
            Self::Off => "off",
        }
    }
}

pub(crate) fn count_items(n: u32) -> String {
    if n == 1 {
        "1 item".into()
    } else {
        format!("{n} items")
    }
}

#[uniffi::export]
pub fn connector_status_label(status: ConnectorStatus) -> String {
    match status {
        ConnectorStatus::Connect => "Connect".into(),
        ConnectorStatus::SetUp => "Set up".into(),
        ConnectorStatus::Connected => "Connected".into(),
        ConnectorStatus::Items { count } => count_items(count),
        ConnectorStatus::NotAllowed => "Not allowed".into(),
        ConnectorStatus::Unavailable { .. } => "Unavailable".into(),
        ConnectorStatus::ComingSoon { .. } => "Coming soon".into(),
        ConnectorStatus::Off => "Off".into(),
    }
}

/// The label is something to do (accent color), not a state (muted).
#[uniffi::export]
pub fn connector_status_is_action(status: ConnectorStatus) -> bool {
    matches!(status, ConnectorStatus::Connect | ConnectorStatus::SetUp)
}

/// State of a connector of this device (not the passwords, nor the mail).
pub(crate) fn status(
    availability: ConnectorAvailability,
    authorization: ConnectorAuthorization,
    enabled: bool,
) -> ConnectorStatus {
    match (availability, authorization) {
        (ConnectorAvailability::Unavailable { reason }, _) => {
            ConnectorStatus::Unavailable { reason }
        }
        (ConnectorAvailability::ComingSoon { reason }, _) => ConnectorStatus::ComingSoon { reason },
        (_, ConnectorAuthorization::Denied) if enabled => ConnectorStatus::NotAllowed,
        (_, ConnectorAuthorization::Authorized) if enabled => ConnectorStatus::Connected,
        _ => ConnectorStatus::Connect,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn status_labels_and_wire() {
        use ConnectorStatus::*;
        let label = connector_status_label;
        assert_eq!(label(Connect), "Connect");
        assert!(connector_status_is_action(Connect) && connector_status_is_action(SetUp));
        assert_eq!(label(Items { count: 3 }), "3 items");
        assert_eq!(label(Items { count: 1 }), "1 item");
        assert!(!connector_status_is_action(Connected));
        assert_eq!(Connected.wire(), "connected");
        assert_eq!(Unavailable { reason: "x".into() }.wire(), "unavailable");
        assert_eq!(Connect.wire(), "needs_permission");
        assert_eq!(NotAllowed.wire(), "denied");
    }

    #[test]
    fn settings_decode_with_missing_keys() {
        let d = DeviceState::in_memory();
        d.set_pref(
            SETTINGS,
            json!({"contacts": {"enabled": true}, "photos": {}}),
        )
        .unwrap();
        let all = load(&d);
        assert_eq!(all.len(), 1);
        let s = &all[&ConnectorKind::Contacts];
        assert!(s.enabled && s.contact_emails && s.contact_phones && !s.precise);
        assert_eq!(s.health_types.len(), 4);
        // What is written comes back.
        let mut all = all.clone();
        let c = ConnectorSettings {
            calendar_ids: Some(vec!["a".into()]),
            health_types: vec![ConnectorHealthType::Sleep],
            ..Default::default()
        };
        all.insert(ConnectorKind::Calendar, c);
        save(&d, &all).unwrap();
        assert_eq!(load(&d), all);
        let id = device_id(&d).unwrap();
        assert_eq!(device_id(&d).unwrap(), id);
        assert_eq!(id.len(), 36);
    }

    /// Written from `scopeSummary` and `status(for:)`.
    #[test]
    fn scopes_and_states() {
        let mut s = ConnectorSettings::default();
        let scope = |s: &ConnectorSettings, k| s.scope(k).unwrap();
        assert_eq!(scope(&s, ConnectorKind::Calendar), "All calendars");
        assert_eq!(scope(&s, ConnectorKind::Contacts), "names, emails, phones");
        assert_eq!(scope(&s, ConnectorKind::Location), "Approximate");
        assert_eq!(
            scope(&s, ConnectorKind::Health),
            "Steps, Sleep, Heart rate, Workouts"
        );
        s.reminder_list_ids = Some(vec!["a".into(), "b".into()]);
        s.contact_emails = false;
        assert_eq!(scope(&s, ConnectorKind::Reminders), "2 lists");
        assert_eq!(scope(&s, ConnectorKind::Contacts), "names, phones");
        assert_eq!(s.scope(ConnectorKind::Finances), None);

        use ConnectorAuthorization::*;
        let st = |a, on| status(ConnectorAvailability::Available, a, on);
        assert_eq!(st(NotDetermined, true), ConnectorStatus::Connect);
        assert_eq!(st(Denied, true), ConnectorStatus::NotAllowed);
        assert_eq!(st(Denied, false), ConnectorStatus::Connect);
        assert_eq!(st(Authorized, true), ConnectorStatus::Connected);
        assert_eq!(st(Authorized, false), ConnectorStatus::Connect);
    }
}
