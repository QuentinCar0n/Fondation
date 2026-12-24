//! "Reclaim database space" (`MobileSettingsDatabaseStorage.swift`): which machines should compact
//! their database, and the notices the user closed.

use std::collections::BTreeSet;

use serde::Deserialize;

/// The answer of `GET /api/database-storage` of one machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DatabaseAnswer {
    /// What names the machine for good: its address.
    pub id: String,
    pub label: String,
    pub body: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DatabaseNotice {
    pub id: String,
    pub label: String,
    /// "1.5 GiB".
    pub size: String,
    /// To run on that machine.
    pub command: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Status {
    reclaimable_bytes: u64,
    compact_command: String,
    recommended: bool,
}

fn closed(raw: &str) -> BTreeSet<&str> {
    raw.split('\n').filter(|id| !id.is_empty()).collect()
}

/// The machines to compact, the largest gain first. `dismissed`: the stored text of
/// `fondation.mobile.dismissedDatabaseStorageNotices`.
#[uniffi::export]
pub fn database_notices(answers: Vec<DatabaseAnswer>, dismissed: String) -> Vec<DatabaseNotice> {
    let closed = closed(&dismissed);
    let mut rows: Vec<(u64, DatabaseNotice)> = answers
        .into_iter()
        .filter(|a| !closed.contains(a.id.as_str()))
        .filter_map(|a| {
            let s: Status = serde_json::from_str(&a.body).ok()?;
            s.recommended.then(|| {
                (
                    s.reclaimable_bytes,
                    DatabaseNotice {
                        id: a.id,
                        label: a.label,
                        size: format!("{:.1} GiB", s.reclaimable_bytes as f64 / 1_073_741_824.0),
                        command: s.compact_command,
                    },
                )
            })
        })
        .collect();
    rows.sort_by_key(|r| std::cmp::Reverse(r.0));
    rows.into_iter().map(|r| r.1).collect()
}

/// The text to store once the notices of these machines are closed too.
#[uniffi::export]
pub fn dismiss_database_notices(dismissed: String, ids: Vec<String>) -> String {
    let mut all = closed(&dismissed);
    all.extend(ids.iter().map(String::as_str));
    all.into_iter().collect::<Vec<_>>().join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn answer(id: &str, bytes: u64, recommended: bool) -> DatabaseAnswer {
        DatabaseAnswer {
            id: id.into(),
            label: id.to_uppercase(),
            body: format!(
                r#"{{"databaseBytes":9,"reclaimableBytes":{bytes},"incrementalVacuumEnabled":false,"compactCommand":"run","recommended":{recommended}}}"#
            ),
        }
    }

    #[test]
    fn the_largest_first_without_the_closed_ones() {
        let all = || {
            vec![
                answer("a", 1_610_612_736, true),
                answer("b", 9_000_000_000, true),
                answer("c", 9_000_000_000, false),
                DatabaseAnswer {
                    body: "no".into(),
                    ..answer("d", 1, true)
                },
            ]
        };
        let rows = database_notices(all(), String::new());
        let shown: Vec<_> = rows
            .iter()
            .map(|r| (r.label.as_str(), r.size.as_str()))
            .collect();
        assert_eq!(shown, [("B", "8.4 GiB"), ("A", "1.5 GiB")]);
        let stored = dismiss_database_notices("z".into(), vec!["b".into(), "a".into()]);
        assert_eq!(stored, "a\nb\nz");
        assert!(database_notices(all(), stored).is_empty());
    }
}
