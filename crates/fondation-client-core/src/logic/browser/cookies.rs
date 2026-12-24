//! "Import cookies from": the cookie file of another browser, and the profiles that take its cookies
//! (`BrowserCookieReader.swift`, `BrowserCookieImport.swift`). The values Chromium encrypts are
//! decrypted by the app, with the key of the platform.

use std::collections::BTreeMap;

use rusqlite::{Connection, OpenFlags, Row};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::logic::error::LogicError;
use crate::logic::state::DeviceState;

const PROFILES: &str = "pref.browser.profiles";
/// Past this many, an import goes to a profile that is there.
const MOST_PROFILES: usize = 10;
/// Seconds from 1601 to 1970.
const WINDOWS_EPOCH: f64 = 11_644_473_600.0;
/// Chromium puts a hash of the host before the value since this version of the file.
const HASHED_HOST: i64 = 24;

/// It has no `Debug`: a value signs in to a site.
#[derive(Clone, PartialEq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct BrowserCookie {
    pub domain: String,
    pub name: String,
    pub value: String,
    pub path: String,
    /// Seconds from 1970. None: until the browser closes.
    pub expires: Option<f64>,
    pub secure: bool,
    pub http_only: bool,
}

/// A cookie as the file has it.
#[derive(Clone, PartialEq, uniffi::Record)]
pub struct BrowserCookieRow {
    /// Its value is empty when it is encrypted.
    pub cookie: BrowserCookie,
    /// "v10", "v11" or "v20", then what the app decrypts.
    pub encrypted: Option<Vec<u8>>,
    /// Bytes to drop from the start of the decrypted value.
    pub skip: u32,
}

fn cookie(r: &Row, expires: Option<f64>) -> rusqlite::Result<BrowserCookie> {
    Ok(BrowserCookie {
        domain: r.get(0)?,
        name: r.get(1)?,
        value: r.get(2)?,
        path: r.get(3)?,
        expires,
        secure: r.get(5)?,
        http_only: r.get(6)?,
    })
}

fn firefox(db: &Connection) -> rusqlite::Result<Vec<BrowserCookieRow>> {
    let sql = "SELECT host, name, value, path, expiry, isSecure, isHttpOnly FROM moz_cookies";
    let mut query = db.prepare(sql)?;
    let rows = query.query_map([], |r| {
        let at = r.get::<_, i64>(4)? as f64;
        // Milliseconds in the recent files.
        let at = if at > 1e11 { at / 1000.0 } else { at };
        Ok(BrowserCookieRow {
            cookie: cookie(r, (at > 0.0).then_some(at))?,
            encrypted: None,
            skip: 0,
        })
    })?;
    rows.collect()
}

fn chromium(db: &Connection) -> rusqlite::Result<Vec<BrowserCookieRow>> {
    let version = db.query_row("SELECT value FROM meta WHERE key = 'version'", [], |r| {
        r.get::<_, String>(0)
    });
    let version: i64 = version.ok().and_then(|v| v.parse().ok()).unwrap_or(0);
    let sql = "SELECT host_key, name, value, path, expires_utc, is_secure, is_httponly, encrypted_value FROM cookies";
    let mut query = db.prepare(sql)?;
    let rows = query.query_map([], |r| {
        let at = r.get::<_, i64>(4)? as f64;
        let cookie = cookie(r, (at > 0.0).then(|| at / 1e6 - WINDOWS_EPOCH))?;
        let encrypted: Vec<u8> = r.get(7)?;
        Ok(BrowserCookieRow {
            encrypted: Some(encrypted).filter(|e| cookie.value.is_empty() && e.len() > 3),
            skip: if version >= HASHED_HOST { 32 } else { 0 },
            cookie,
        })
    })?;
    let mut rows: Vec<_> = rows.collect::<rusqlite::Result<_>>()?;
    rows.retain(|r| r.encrypted.is_some() || !r.cookie.value.is_empty());
    Ok(rows)
}

/// The cookies of a copy of the file: `cookies.sqlite` of Firefox, `Cookies` of the others.
#[uniffi::export]
pub fn read_browser_cookies(
    file: String,
    is_firefox: bool,
) -> Result<Vec<BrowserCookieRow>, LogicError> {
    let failed = |_| LogicError::Json {
        detail: "Could not open the cookie database.".into(),
    };
    let db = Connection::open_with_flags(file, OpenFlags::SQLITE_OPEN_READ_ONLY).map_err(failed)?;
    // The file is not ours.
    db.pragma_update(None, "trusted_schema", false)
        .map_err(failed)?;
    if is_firefox {
        firefox(&db)
    } else {
        chromium(&db)
    }
    .map_err(failed)
}

/// What waits for its profile to open, with the new cookies in it.
#[derive(Clone, PartialEq, uniffi::Record)]
pub struct BrowserCookieMerge {
    /// To keep, encrypted by the platform.
    pub json: String,
    /// New ones that are not over.
    pub count: u32,
}

/// `kept`: what an import before left. The same domain, name and path: the new one wins.
#[uniffi::export]
pub fn merge_browser_cookies(
    kept: Option<String>,
    cookies: Vec<BrowserCookie>,
    now_ms: i64,
) -> BrowserCookieMerge {
    let old: Vec<BrowserCookie> = kept
        .and_then(|k| serde_json::from_str(&k).ok())
        .unwrap_or_default();
    let now = now_ms as f64 / 1000.0;
    let mut fresh = cookies;
    fresh.retain(|c| c.expires.is_none_or(|at| at > now));
    let count = fresh.len() as u32;
    let mut all = BTreeMap::new();
    for c in old.into_iter().chain(fresh) {
        all.insert((c.domain.clone(), c.name.clone(), c.path.clone()), c);
    }
    let all: Vec<_> = all.into_values().collect();
    BrowserCookieMerge {
        json: serde_json::to_string(&all).unwrap_or("[]".into()),
        count,
    }
}

/// The cookies of `BrowserCookieMerge::json`.
#[uniffi::export]
pub fn browser_cookies(json: String) -> Vec<BrowserCookie> {
    serde_json::from_str(&json).unwrap_or_default()
}

/// The profiles of the browser, "Default" when none was ever made.
#[uniffi::export]
pub fn browser_profiles(state: &DeviceState) -> Vec<String> {
    let kept = state.pref(PROFILES);
    let list = match kept {
        Some(Value::String(json)) => serde_json::from_str(&json).ok(),
        Some(list) => serde_json::from_value(list).ok(),
        None => None,
    };
    list.unwrap_or(vec!["Default".into()])
}

/// "New profile" is offered.
#[uniffi::export]
pub fn can_add_browser_profile(profiles: Vec<String>) -> bool {
    profiles.len() < MOST_PROFILES
}

/// "Chrome cookies", then "Chrome cookies 2".
#[uniffi::export]
pub fn imported_profile_name(browser: String, profiles: Vec<String>) -> String {
    let first = format!("{browser} cookies");
    let next = (2..).map(|n| format!("{first} {n}"));
    let mut names = std::iter::once(first.clone()).chain(next);
    names.find(|n| !profiles.contains(n)).unwrap_or(first)
}

/// "Blank profile 1".
#[uniffi::export]
pub fn blank_profile_name(profiles: Vec<String>) -> String {
    let mut names = (1..).map(|n| format!("Blank profile {n}"));
    names.find(|n| !profiles.contains(n)).unwrap_or_default()
}

/// Written from the Swift reader: it has no Swift tests.
#[cfg(test)]
mod tests {
    use super::*;

    fn file(sql: &str) -> (tempfile::TempDir, String) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("Cookies");
        let db = Connection::open(&path).unwrap();
        db.execute_batch(sql).unwrap();
        (dir, path.to_string_lossy().into())
    }

    fn read(sql: &str, is_firefox: bool) -> Vec<BrowserCookieRow> {
        let (_dir, path) = file(sql);
        read_browser_cookies(path, is_firefox).ok().unwrap()
    }

    #[test]
    fn firefox_has_plain_values() {
        let rows = read(
            "CREATE TABLE moz_cookies (host TEXT, name TEXT, value TEXT, path TEXT, expiry INTEGER, isSecure INTEGER, isHttpOnly INTEGER);
             INSERT INTO moz_cookies VALUES ('.a.test', 'id', 'x', '/', 1900000000000, 1, 0), ('b.test', 's', 'y', '/p', 0, 0, 1);",
            true,
        );
        let c = &rows[0].cookie;
        assert_eq!(
            (c.expires, c.secure, c.http_only),
            (Some(1.9e9), true, false)
        );
        assert_eq!(rows[1].cookie.expires, None);
        assert!(rows[1].encrypted.is_none());
    }

    #[test]
    fn chromium_encrypts_them() {
        let rows = read(
            "CREATE TABLE meta (key TEXT, value TEXT); INSERT INTO meta VALUES ('version', '24');
             CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, encrypted_value BLOB);
             INSERT INTO cookies VALUES ('.a.test', 'id', '', '/', 13544473600000000, 1, 1, X'76313041'), ('b.test', 'p', 'plain', '/', 0, 0, 0, X''), ('b.test', 'none', '', '/', 0, 0, 0, X'');",
            false,
        );
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].cookie.expires, Some(1.9e9));
        assert_eq!(
            (rows[0].skip, rows[0].encrypted.as_deref()),
            (32, Some(&b"v10A"[..]))
        );
        assert!(rows[1].encrypted.is_none() && rows[1].cookie.value == "plain");
        let (_dir, other) = file("CREATE TABLE x (y)");
        assert!(read_browser_cookies(other, false).is_err());
    }

    #[test]
    fn the_new_cookie_wins() {
        let c = |name: &str, value: &str, expires| BrowserCookie {
            domain: "a".into(),
            name: name.into(),
            value: value.into(),
            path: "/".into(),
            expires,
            secure: false,
            http_only: false,
        };
        let first = merge_browser_cookies(None, vec![c("x", "1", None), c("y", "1", None)], 5_000);
        let over = c("z", "1", Some(4.0));
        let next =
            merge_browser_cookies(Some(first.json), vec![c("x", "2", Some(9.0)), over], 5_000);
        assert_eq!(next.count, 1);
        let values: Vec<_> = browser_cookies(next.json)
            .into_iter()
            .map(|c| c.value)
            .collect();
        assert_eq!(values, ["2", "1"]);
    }

    #[test]
    fn profiles_have_names_of_their_own() {
        let state = DeviceState::in_memory();
        assert_eq!(browser_profiles(&state), ["Default"]);
        state.set_pref(PROFILES, r#"["A","B"]"#.into()).unwrap();
        assert_eq!(browser_profiles(&state), ["A", "B"]);
        let has = |names: &[&str]| names.iter().map(|n| n.to_string()).collect::<Vec<_>>();
        let name = |names: &[&str]| imported_profile_name("Edge".into(), has(names));
        assert_eq!(name(&["Default"]), "Edge cookies");
        assert_eq!(name(&["Edge cookies", "Edge cookies 2"]), "Edge cookies 3");
        assert_eq!(
            blank_profile_name(has(&["Blank profile 1"])),
            "Blank profile 2"
        );
        assert!(!can_add_browser_profile(vec![String::new(); 10]));
    }
}
