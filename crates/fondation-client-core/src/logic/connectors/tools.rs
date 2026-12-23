//! The tools: what the app reads for one, and the JSON the agent gets. Days are those of `tz`, the
//! zone of the device.

use chrono::{DateTime, Days, NaiveDate, SecondsFormat, TimeZone};
use serde_json::{Map, Value, json};

use super::catalog::{ConnectorHealthType, ConnectorKind};
use super::settings::ConnectorSettings;
use crate::logic::swift;
use crate::logic::viewer::json_number;

const DAY_S: i64 = 86_400;
const MAX_SPAN_S: i64 = 62 * DAY_S;
const MAX_EVENTS: u32 = 200;

/// What the app reads in the system.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum ConnectorRead {
    /// Events that touch the time from `start_ms` to `end_ms`, in order of their start.
    Calendar {
        start_ms: i64,
        end_ms: i64,
        /// None: all of them.
        calendar_ids: Option<Vec<String>>,
        limit: u32,
    },
    Reminders {
        list_ids: Option<Vec<String>>,
        /// Only the list of this name, whatever its case.
        list_name: Option<String>,
        include_completed: bool,
        limit: u32,
    },
    /// By name, then by address, then by number, without repeating a person. An empty query: the
    /// first contacts.
    Contacts {
        query: String,
        by_email: bool,
        by_phone: bool,
        limit: u32,
    },
    /// Give up after 20 s ("No location fix in time.").
    Location { precise: bool },
    /// Samples from `start_ms` to `end_ms`, of these types only.
    Health {
        start_ms: i64,
        end_ms: i64,
        types: Vec<ConnectorHealthType>,
    },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ConnectorEvent {
    pub title: String,
    pub start_ms: i64,
    pub end_ms: i64,
    pub all_day: bool,
    pub location: Option<String>,
    pub calendar: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ConnectorReminder {
    pub title: String,
    pub due_ms: Option<i64>,
    pub completed: bool,
    pub priority: i64,
    pub list: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ConnectorContact {
    pub given_name: String,
    pub family_name: String,
    pub organization: String,
    pub emails: Vec<String>,
    pub phones: Vec<String>,
}

/// A value at a time: steps, or heart beats per minute.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct ConnectorHealthValue {
    pub at_ms: i64,
    pub value: f64,
}

/// A night, a nap, a workout.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct ConnectorHealthSpan {
    pub start_ms: i64,
    pub end_ms: i64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum ConnectorData {
    Calendar {
        events: Vec<ConnectorEvent>,
    },
    Reminders {
        reminders: Vec<ConnectorReminder>,
    },
    Contacts {
        contacts: Vec<ConnectorContact>,
    },
    Location {
        latitude: f64,
        longitude: f64,
        accuracy_m: f64,
        /// The system gave an approximate place.
        reduced: bool,
        at_ms: i64,
    },
    Health {
        /// One total per day, at any time of it.
        steps: Vec<ConnectorHealthValue>,
        /// One average per day.
        heart_rate: Vec<ConnectorHealthValue>,
        /// Time asleep, without the time awake in bed.
        sleep: Vec<ConnectorHealthSpan>,
        workouts: Vec<ConnectorHealthSpan>,
    },
    /// The text goes to the agent.
    Failed {
        message: String,
    },
}

fn at<Tz: TimeZone>(tz: &Tz, ms: i64) -> DateTime<Tz> {
    tz.timestamp_millis_opt(ms).earliest().unwrap_or_else(|| {
        tz.timestamp_millis_opt(0)
            .earliest()
            .expect("the epoch exists")
    })
}

fn day_of<Tz: TimeZone>(tz: &Tz, ms: i64) -> NaiveDate {
    at(tz, ms).date_naive()
}

/// First moment of a day; the clock may skip midnight.
fn start_of<Tz: TimeZone>(tz: &Tz, day: NaiveDate) -> i64 {
    (0..24)
        .find_map(|h| {
            tz.from_local_datetime(&day.and_hms_opt(h, 0, 0)?)
                .earliest()
        })
        .map_or(0, |t| t.timestamp_millis())
}

/// The same time some days later.
fn add_days<Tz: TimeZone>(tz: &Tz, ms: i64, days: u64) -> i64 {
    at(tz, ms)
        .checked_add_days(Days::new(days))
        .map_or(ms + days as i64 * DAY_S * 1000, |t| t.timestamp_millis())
}

/// "2026-12-23T09:00:00+01:00".
fn iso<Tz: TimeZone>(tz: &Tz, ms: i64) -> String
where
    Tz::Offset: std::fmt::Display,
{
    at(tz, ms).to_rfc3339_opts(SecondsFormat::Secs, true)
}

/// A date and time with its zone, or a day.
fn date_arg<Tz: TimeZone>(tz: &Tz, v: Option<&Value>) -> Option<i64> {
    let s = v?.as_str()?;
    if let Ok(t) = DateTime::parse_from_rfc3339(s) {
        return Some(t.timestamp_millis());
    }
    let day = NaiveDate::parse_from_str(s, "%Y-%m-%d").ok()?;
    Some(start_of(tz, day))
}

/// A whole number between 1 and `max`.
fn number_arg(args: &Map<String, Value>, key: &str, default: i64, max: i64) -> i64 {
    let n = args.get(key).filter(|v| v.is_number());
    n.and_then(Value::as_f64)
        .map_or(default, |n| n as i64)
        .clamp(1, max)
}

/// The connector of a tool this device runs.
pub(crate) fn kind_of(tool: &str) -> Option<ConnectorKind> {
    Some(match tool {
        "calendar_events" => ConnectorKind::Calendar,
        "reminders_list" => ConnectorKind::Reminders,
        "contacts_search" => ConnectorKind::Contacts,
        "location_current" => ConnectorKind::Location,
        "health_summary" => ConnectorKind::Health,
        _ => return None,
    })
}

/// What to read for a tool, or why it cannot.
pub(crate) fn plan<Tz: TimeZone>(
    tool: &str,
    args: &Map<String, Value>,
    s: &ConnectorSettings,
    now_ms: i64,
    tz: &Tz,
) -> Result<ConnectorRead, String> {
    let kind = kind_of(tool).ok_or_else(|| format!("Unknown tool {tool}."))?;
    let text = |key: &str| args.get(key).and_then(Value::as_str);
    Ok(match kind {
        ConnectorKind::Calendar => {
            let start =
                date_arg(tz, args.get("start")).unwrap_or_else(|| start_of(tz, day_of(tz, now_ms)));
            let days = number_arg(args, "days", 7, 31) as u64;
            let mut end =
                date_arg(tz, args.get("end")).unwrap_or_else(|| add_days(tz, start, days));
            if end <= start {
                end = add_days(tz, start, 1);
            }
            ConnectorRead::Calendar {
                start_ms: start,
                end_ms: end.min(start + MAX_SPAN_S * 1000),
                calendar_ids: s.calendar_ids.clone(),
                limit: MAX_EVENTS,
            }
        }
        ConnectorKind::Reminders => ConnectorRead::Reminders {
            list_ids: s.reminder_list_ids.clone(),
            list_name: text("list").filter(|n| !n.is_empty()).map(Into::into),
            include_completed: args
                .get("include_completed")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            limit: number_arg(args, "limit", 50, 200) as u32,
        },
        ConnectorKind::Contacts => {
            let query = swift::trim(text("query").unwrap_or_default()).to_string();
            let digits = query.chars().filter(|c| swift::is_number(*c)).count();
            ConnectorRead::Contacts {
                by_email: s.contact_emails && query.contains('@'),
                by_phone: s.contact_phones && digits >= 4,
                limit: number_arg(args, "limit", 10, 25) as u32,
                query,
            }
        }
        ConnectorKind::Location => ConnectorRead::Location { precise: s.precise },
        _ => {
            let days = number_arg(args, "days", 7, 30) as u64;
            let today = day_of(tz, now_ms);
            let first = today.checked_sub_days(Days::new(days - 1)).unwrap_or(today);
            let next = today.checked_add_days(Days::new(1)).unwrap_or(today);
            ConnectorRead::Health {
                start_ms: start_of(tz, first),
                end_ms: start_of(tz, next),
                types: s.health_types.clone(),
            }
        }
    })
}

fn put<T: Into<Value>>(o: &mut Value, key: &str, v: Option<T>) {
    if let Some(v) = v {
        o[key] = v.into();
    }
}

/// The JSON of the agent for what the app read. `read`: of `plan`.
pub(crate) fn result<Tz: TimeZone>(
    read: &ConnectorRead,
    data: ConnectorData,
    s: &ConnectorSettings,
    tz: &Tz,
) -> Result<Value, String>
where
    Tz::Offset: std::fmt::Display,
{
    Ok(match (read, data) {
        (_, ConnectorData::Failed { message }) => return Err(message),
        (
            ConnectorRead::Calendar {
                start_ms,
                end_ms,
                limit,
                ..
            },
            ConnectorData::Calendar { mut events },
        ) => {
            events.truncate(*limit as usize);
            let rows: Vec<Value> = events
                .into_iter()
                .map(|e| {
                    let mut o = json!({"title": e.title, "start": iso(tz, e.start_ms),
                        "end": iso(tz, e.end_ms), "all_day": e.all_day, "calendar": e.calendar});
                    put(&mut o, "location", e.location.filter(|l| !l.is_empty()));
                    o
                })
                .collect();
            json!({"count": rows.len(), "range_start": iso(tz, *start_ms),
                "range_end": iso(tz, *end_ms), "events": rows})
        }
        (ConnectorRead::Reminders { limit, .. }, ConnectorData::Reminders { mut reminders }) => {
            reminders.truncate(*limit as usize);
            let rows: Vec<Value> = reminders
                .into_iter()
                .map(|r| {
                    let mut o = json!({"title": r.title, "completed": r.completed,
                        "priority": r.priority, "list": r.list});
                    put(&mut o, "due", r.due_ms.map(|ms| iso(tz, ms)));
                    o
                })
                .collect();
            json!({"count": rows.len(), "reminders": rows})
        }
        (ConnectorRead::Contacts { limit, .. }, ConnectorData::Contacts { mut contacts }) => {
            contacts.truncate(*limit as usize);
            let rows: Vec<Value> = contacts
                .into_iter()
                .map(|c| {
                    let names = [c.given_name, c.family_name];
                    let names: Vec<_> = names.into_iter().filter(|n| !n.is_empty()).collect();
                    let mut o = json!({"name": names.join(" ")});
                    let organization = Some(c.organization).filter(|o| !o.is_empty());
                    put(&mut o, "organization", organization);
                    // Whatever the app read: only what the user allows leaves.
                    put(&mut o, "emails", s.contact_emails.then_some(c.emails));
                    put(&mut o, "phones", s.contact_phones.then_some(c.phones));
                    o
                })
                .collect();
            json!({"count": rows.len(), "contacts": rows})
        }
        (
            ConnectorRead::Location { precise },
            ConnectorData::Location {
                latitude,
                longitude,
                accuracy_m,
                reduced,
                at_ms,
            },
        ) => {
            let reduced = reduced || !precise;
            // About one kilometer.
            let round = |v: f64| {
                if reduced {
                    (v * 100.0).round() / 100.0
                } else {
                    v
                }
            };
            let accuracy = if reduced {
                accuracy_m.max(1000.0)
            } else {
                accuracy_m
            };
            json!({"precision": if reduced { "approximate" } else { "precise" },
                "latitude": json_number(round(latitude)),
                "longitude": json_number(round(longitude)),
                "accuracy_m": accuracy as i64, "timestamp": iso(tz, at_ms)})
        }
        (
            ConnectorRead::Health {
                start_ms,
                end_ms,
                types,
            },
            ConnectorData::Health {
                steps,
                heart_rate,
                sleep,
                workouts,
            },
        ) => {
            let has = |t| types.contains(&t);
            let pick = |t, list: Vec<ConnectorHealthValue>| if has(t) { list } else { vec![] };
            let steps = pick(ConnectorHealthType::Steps, steps);
            let heart = pick(ConnectorHealthType::HeartRate, heart_rate);
            let spans = |t, list: Vec<ConnectorHealthSpan>| if has(t) { list } else { vec![] };
            let sleep = spans(ConnectorHealthType::Sleep, sleep);
            let workouts = spans(ConnectorHealthType::Workouts, workouts);
            let (first, end) = (day_of(tz, *start_ms), day_of(tz, *end_ms));
            let days: Vec<Value> = first
                .iter_days()
                .take_while(|d| *d < end)
                .map(|day| {
                    let on = |ms: i64| day_of(tz, ms) == day;
                    let value = |list: &[ConnectorHealthValue]| {
                        list.iter().rfind(|v| on(v.at_ms)).map(|v| v.value)
                    };
                    let mut o = json!({"date": day.format("%Y-%m-%d").to_string()});
                    put(&mut o, "steps", value(&steps).map(|v| v as i64));
                    put(
                        &mut o,
                        "heart_rate_avg",
                        value(&heart).map(|v| v.round() as i64),
                    );
                    // A night counts for the day it ends.
                    let nights: Vec<i64> = sleep
                        .iter()
                        .filter(|s| on(s.end_ms))
                        .map(|s| s.end_ms - s.start_ms)
                        .collect();
                    let hours = nights.iter().sum::<i64>() as f64 / 3_600_000.0;
                    let hours = json_number((hours * 10.0).round() / 10.0);
                    put(&mut o, "sleep_hours", (!nights.is_empty()).then_some(hours));
                    let done: Vec<i64> = workouts
                        .iter()
                        .filter(|w| on(w.start_ms))
                        .map(|w| (w.end_ms - w.start_ms) / 60_000)
                        .collect();
                    put(&mut o, "workouts", (!done.is_empty()).then_some(done.len()));
                    let minutes = (!done.is_empty()).then(|| done.iter().sum::<i64>());
                    put(&mut o, "workout_minutes", minutes);
                    o
                })
                .collect();
            let types: Vec<_> = types.iter().map(|t| t.wire()).collect();
            json!({"count": days.len(), "types": types, "days": days})
        }
        _ => return Err("The app read something else than what was asked.".into()),
    })
}

/// Written from `DeviceConnectorProviders.swift`.
#[cfg(test)]
mod tests {
    use super::*;
    use chrono::FixedOffset;

    fn paris() -> FixedOffset {
        FixedOffset::east_opt(3600).unwrap()
    }
    fn ms(s: &str) -> i64 {
        DateTime::parse_from_rfc3339(s).unwrap().timestamp_millis()
    }
    const NOW: &str = "2026-12-23T18:30:00+01:00";
    fn ask(tool: &str, args: Value) -> ConnectorRead {
        let s = ConnectorSettings::default();
        let args = args.as_object().unwrap().clone();
        plan(tool, &args, &s, ms(NOW), &paris()).unwrap()
    }
    fn range(args: Value) -> (String, String) {
        let ConnectorRead::Calendar {
            start_ms, end_ms, ..
        } = ask("calendar_events", args)
        else {
            panic!()
        };
        (iso(&paris(), start_ms), iso(&paris(), end_ms))
    }

    #[test]
    fn calendar_ranges() {
        let r = |a: &str, b: &str| (a.to_string(), b.to_string());
        assert_eq!(
            range(json!({})),
            r("2026-12-23T00:00:00+01:00", "2026-12-30T00:00:00+01:00")
        );
        assert_eq!(
            range(json!({"start": "2026-12-24", "days": 99})),
            r("2026-12-24T00:00:00+01:00", "2027-01-24T00:00:00+01:00")
        );
        assert_eq!(
            range(json!({"start": "2026-12-24T10:00:00Z", "end": "2026-12-01"})),
            r("2026-12-24T11:00:00+01:00", "2026-12-25T11:00:00+01:00")
        );
        assert_eq!(
            range(json!({"start": "2026-01-01", "end": "2026-12-01"})).1,
            "2026-03-04T00:00:00+01:00"
        );
        let unknown = plan(
            "photos",
            &Map::new(),
            &ConnectorSettings::default(),
            0,
            &paris(),
        );
        assert_eq!(unknown, Err("Unknown tool photos.".into()));
    }

    #[test]
    fn limits_and_searches() {
        let ConnectorRead::Reminders {
            limit, list_name, ..
        } = ask("reminders_list", json!({"limit": 999, "list": ""}))
        else {
            panic!()
        };
        assert_eq!((limit, list_name), (200, None));
        let c = |q: &str| match ask("contacts_search", json!({"query": q, "limit": 0})) {
            ConnectorRead::Contacts {
                query,
                by_email,
                by_phone,
                limit,
            } => (query, by_email, by_phone, limit),
            _ => panic!(),
        };
        assert_eq!(c(" a@b.c "), ("a@b.c".into(), true, false, 1));
        assert_eq!(c("06 12"), ("06 12".into(), false, true, 1));
    }

    fn answer(read: &ConnectorRead, data: ConnectorData, s: &ConnectorSettings) -> String {
        result(read, data, s, &paris()).unwrap().to_string()
    }

    #[test]
    fn events_and_reminders_drop_empty_fields() {
        let s = ConnectorSettings::default();
        let read = ask("calendar_events", json!({}));
        let events = vec![ConnectorEvent {
            title: "Lunch".into(),
            start_ms: ms("2026-12-23T11:00:00Z"),
            end_ms: ms("2026-12-23T12:00:00Z"),
            all_day: false,
            location: Some(String::new()),
            calendar: "Home".into(),
        }];
        assert_eq!(
            answer(&read, ConnectorData::Calendar { events }, &s),
            r#"{"count":1,"events":[{"all_day":false,"calendar":"Home","end":"2026-12-23T13:00:00+01:00","start":"2026-12-23T12:00:00+01:00","title":"Lunch"}],"range_end":"2026-12-30T00:00:00+01:00","range_start":"2026-12-23T00:00:00+01:00"}"#
        );
        let read = ask("reminders_list", json!({"limit": 1}));
        let r = |due_ms| ConnectorReminder {
            title: "Milk".into(),
            due_ms,
            completed: false,
            priority: 0,
            list: "Home".into(),
        };
        let reminders = vec![r(None), r(Some(0))];
        assert_eq!(
            answer(&read, ConnectorData::Reminders { reminders }, &s),
            r#"{"count":1,"reminders":[{"completed":false,"list":"Home","priority":0,"title":"Milk"}]}"#
        );
    }

    #[test]
    fn contacts_give_only_what_is_allowed() {
        let s = ConnectorSettings {
            contact_phones: false,
            ..Default::default()
        };
        let contacts = vec![ConnectorContact {
            given_name: "Ada".into(),
            family_name: String::new(),
            organization: String::new(),
            emails: vec!["a@b.c".into()],
            phones: vec!["1234".into()],
        }];
        let read = ask("contacts_search", json!({}));
        assert_eq!(
            answer(&read, ConnectorData::Contacts { contacts }, &s),
            r#"{"contacts":[{"emails":["a@b.c"],"name":"Ada"}],"count":1}"#
        );
        let failed = ConnectorData::Failed {
            message: "no".into(),
        };
        assert_eq!(result(&read, failed, &s, &paris()), Err("no".into()));
    }

    #[test]
    fn an_approximate_place_is_rounded() {
        let s = ConnectorSettings::default();
        let fix = |reduced| ConnectorData::Location {
            latitude: 48.85661,
            longitude: 2.0,
            accuracy_m: 12.7,
            reduced,
            at_ms: 0,
        };
        let read = ConnectorRead::Location { precise: false };
        assert_eq!(
            answer(&read, fix(false), &s),
            r#"{"accuracy_m":1000,"latitude":48.86,"longitude":2,"precision":"approximate","timestamp":"1970-01-01T01:00:00+01:00"}"#
        );
        let read = ConnectorRead::Location { precise: true };
        assert!(answer(&read, fix(false), &s).contains(r#""latitude":48.85661"#));
        assert!(answer(&read, fix(true), &s).contains("approximate"));
    }

    #[test]
    fn health_days_are_all_there() {
        let read = ask("health_summary", json!({"days": 2}));
        let ConnectorRead::Health {
            start_ms, end_ms, ..
        } = &read
        else {
            panic!()
        };
        assert_eq!(iso(&paris(), *start_ms), "2026-12-22T00:00:00+01:00");
        assert_eq!(iso(&paris(), *end_ms), "2026-12-24T00:00:00+01:00");
        let v = |at: &str, value| ConnectorHealthValue {
            at_ms: ms(at),
            value,
        };
        let span = |a: &str, b: &str| ConnectorHealthSpan {
            start_ms: ms(a),
            end_ms: ms(b),
        };
        let data = ConnectorData::Health {
            steps: vec![v("2026-12-22T00:00:00+01:00", 1234.9)],
            heart_rate: vec![v("2026-12-23T00:00:00+01:00", 61.5)],
            // Two parts of one night: 4 h and 3 h.
            sleep: vec![
                span("2026-12-22T22:00:00+01:00", "2026-12-23T02:00:00+01:00"),
                span("2026-12-23T03:00:00+01:00", "2026-12-23T06:00:00+01:00"),
            ],
            workouts: vec![span(
                "2026-12-22T10:00:00+01:00",
                "2026-12-22T10:30:59+01:00",
            )],
        };
        assert_eq!(
            answer(&read, data, &ConnectorSettings::default()),
            r#"{"count":2,"days":[{"date":"2026-12-22","steps":1234,"workout_minutes":30,"workouts":1},{"date":"2026-12-23","heart_rate_avg":62,"sleep_hours":7}],"types":["steps","sleep","heart_rate","workouts"]}"#
        );
    }
}
