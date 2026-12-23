//! A GUI-launched daemon (embedded in Fondation.app) inherits launchd's minimal PATH
//! (`/usr/bin:/bin:/usr/sbin:/sbin`), so provider CLIs installed in `~/.local/bin`,
//! `/opt/homebrew/bin`, etc. are "Not found". Read the user's login-shell PATH
//! once at startup and merge it with the common install directories.
//!
//! Windows: a daemon started by the logon task or by an older session can miss PATH changes
//! made since (npm and the Claude installer edit the user PATH, Node and Git the one of the
//! machine). Merge in the machine PATH and the user PATH of the registry and the usual install directories (`%APPDATA%\npm`,
//! `%LOCALAPPDATA%\Programs\claude`, `%USERPROFILE%\.local\bin`).

#[cfg(windows)]
use windows_sys::Win32::System::Registry::{HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};

#[cfg(unix)]
use std::path::Path;
#[cfg(unix)]
use std::process::{Command, Stdio};
#[cfg(unix)]
use std::time::Duration;

#[cfg(unix)]
const MARK: &str = "__FONDATION_PATH__";

/// PATH separator.
#[cfg(unix)]
const SEP: char = ':';
#[cfg(windows)]
const SEP: char = ';';

/// Extra directories where provider CLIs are commonly installed.
#[cfg(unix)]
fn common_dirs(home: &str) -> Vec<String> {
    vec![
        format!("{home}/.local/bin"),
        "/opt/homebrew/bin".into(),
        "/opt/homebrew/sbin".into(),
        "/usr/local/bin".into(),
        format!("{home}/.bun/bin"),
        format!("{home}/.opencode/bin"),
        format!("{home}/.npm-global/bin"),
        format!("{home}/.cargo/bin"),
        format!("{home}/.volta/bin"),
        format!("{home}/Library/pnpm"),
    ]
}

/// Merge PATH lists, keeping the first occurrence of each entry. Windows compares entries
/// without case and without a trailing backslash (`C:\X\` and `c:\x` are one directory).
pub fn merge_paths(parts: &[&str]) -> String {
    let mut seen = std::collections::HashSet::new();
    let mut out: Vec<&str> = Vec::new();
    for part in parts {
        for dir in part.split(SEP) {
            if !dir.is_empty() && seen.insert(path_key(dir)) {
                out.push(dir);
            }
        }
    }
    out.join(&SEP.to_string())
}

#[cfg(unix)]
fn path_key(dir: &str) -> String {
    dir.to_string()
}

#[cfg(windows)]
fn path_key(dir: &str) -> String {
    let d = dir.trim_end_matches(['\\', '/']);
    if d.is_empty() { dir } else { d }.to_lowercase()
}

/// Extract the PATH printed between markers (shell startup files may print noise).
#[cfg(unix)]
pub fn parse_marked(out: &str) -> Option<String> {
    let start = out.find(MARK)? + MARK.len();
    let end = start + out[start..].find(MARK)?;
    let p = out[start..end].trim();
    (!p.is_empty()).then(|| p.to_string())
}

#[cfg(unix)]
fn login_shell_path() -> Option<String> {
    let shell = std::env::var("SHELL")
        .ok()
        .filter(|s| Path::new(s).is_absolute())
        .unwrap_or_else(|| fondation_platform::shell::posix_shell().program.into());
    let mut child = Command::new(&shell)
        .args(["-ilc", &format!("printf '{MARK}%s{MARK}' \"$PATH\"")])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    // Never hang startup on a slow or interactive shell config.
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if std::time::Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(20))
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
    let out = child.wait_with_output().ok()?;
    parse_marked(&String::from_utf8_lossy(&out.stdout))
}

/// Enrich this process's PATH. Must run before any other thread starts.
#[cfg(unix)]
pub fn enrich_process_path() {
    if std::env::var_os("FONDATION_KEEP_PATH").is_some() {
        return; // tests and sandboxes that deliberately restrict PATH
    }
    let current = std::env::var("PATH").unwrap_or_default();
    let home = std::env::var("HOME").unwrap_or_default();
    let shell = login_shell_path().unwrap_or_default();
    let common = common_dirs(&home).join(":");
    let merged = merge_paths(&[&current, &shell, &common]);
    if merged != current {
        // SAFETY: called first thing in `main`, before the tokio runtime or any thread exists.
        unsafe { std::env::set_var("PATH", merged) };
    }
    // The Claude CLI finds its Keychain sign-in by user name: without USER it reports
    // "Not logged in". launchd sets it, but a bare environment (`env -i`, some helpers) does not.
    for (key, value) in missing_user_vars(
        std::env::var("USER").ok().as_deref(),
        std::env::var("LOGNAME").ok().as_deref(),
        current_user_name,
    ) {
        // SAFETY: same as above, no other thread exists yet.
        unsafe { std::env::set_var(key, value) };
    }
}

/// Enrich this process's PATH. Must run before any other thread starts.
#[cfg(windows)]
pub fn enrich_process_path() {
    if std::env::var_os("FONDATION_KEEP_PATH").is_some() {
        return; // tests and sandboxes that deliberately restrict PATH
    }
    let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let current = std::env::var("PATH").unwrap_or_default();
    let merged = windows_path(
        &current,
        var("APPDATA").as_deref(),
        var("LOCALAPPDATA").as_deref(),
        var("USERPROFILE").as_deref(),
        &[
            registry_path(HKEY_LOCAL_MACHINE, MACHINE_ENV_KEY),
            registry_path(HKEY_CURRENT_USER, USER_ENV_KEY),
        ],
    );
    if merged != current {
        // SAFETY: called first thing in `main`, before the tokio runtime or any thread exists.
        unsafe { std::env::set_var("PATH", merged) };
    }
}

/// Give the process a `HOME` on Windows (the logon task starts the daemon without it, and
/// `~/.claude`, `~/.codex`, bots, accounts and worktree folders all read it). A `HOME` that is
/// not a full Windows path (missing, empty, or the Git Bash form `/c/Users/x`) is replaced by
/// `%USERPROFILE%` when the profile is one; a full one is kept. Unix: nothing to do.
/// Must run before any other thread starts.
pub fn ensure_home() {
    #[cfg(windows)]
    if let Some(home) = home_to_set(
        std::env::var_os("HOME").as_deref(),
        std::env::var_os("USERPROFILE").as_deref(),
    ) {
        // SAFETY: called first thing in `main`, before the tokio runtime or any thread exists.
        unsafe { std::env::set_var("HOME", home) };
    }
}

/// The `HOME` to set: the profile when `HOME` is not usable on Windows (missing, empty or a
/// Git Bash form like `/c/Users/x`, as `fondation_platform::paths::windows_home_from` judges
/// it) and the profile is.
#[cfg(any(windows, test))]
fn home_to_set(
    home: Option<&std::ffi::OsStr>,
    profile: Option<&std::ffi::OsStr>,
) -> Option<std::ffi::OsString> {
    use fondation_platform::paths::windows_home_from;
    if windows_home_from(home, None).is_some() {
        return None;
    }
    windows_home_from(None, profile).map(Into::into)
}

/// The current PATH, then those of the registry (`registry`: the machine's, the user's, the order
/// Windows gives a new session), then the usual install directories of the provider CLIs; each
/// directory once.
#[cfg(windows)]
fn windows_path(
    current: &str,
    appdata: Option<&str>,
    local_appdata: Option<&str>,
    userprofile: Option<&str>,
    registry: &[Option<String>],
) -> String {
    let mut common = Vec::new();
    if let Some(d) = appdata {
        common.push(format!(r"{d}\npm"));
    }
    if let Some(d) = local_appdata {
        common.push(format!(r"{d}\Programs\claude"));
    }
    if let Some(d) = userprofile {
        common.push(format!(r"{d}\.local\bin"));
    }
    let common = common.join(";");
    let mut parts = vec![current];
    parts.extend(registry.iter().flatten().map(String::as_str));
    parts.push(&common);
    merge_paths(&parts)
}

/// The user PATH: `Path` of `HKCU\Environment`.
#[cfg(windows)]
const USER_ENV_KEY: &str = "Environment";

/// The machine PATH: `Path` of this key of `HKLM`, readable by every account.
#[cfg(windows)]
const MACHINE_ENV_KEY: &str = r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment";

/// `Path` of `<hive>\<key>`, cut at the first NUL, `%VAR%` references of a `REG_EXPAND_SZ`
/// expanded. RegGetValueW refuses `RRF_RT_REG_EXPAND_SZ` without `RRF_NOEXPAND`, so the raw
/// value is read and expanded here (ExpandEnvironmentStringsW).
#[cfg(windows)]
fn registry_path(hive: HKEY, key: &str) -> Option<String> {
    use windows_sys::Win32::Foundation::{ERROR_MORE_DATA, ERROR_SUCCESS};
    use windows_sys::Win32::System::Environment::ExpandEnvironmentStringsW;
    use windows_sys::Win32::System::Registry::{
        REG_EXPAND_SZ, RRF_NOEXPAND, RRF_RT_REG_EXPAND_SZ, RRF_RT_REG_SZ, RegGetValueW,
    };
    let wide = |s: &str| s.encode_utf16().chain(Some(0)).collect::<Vec<u16>>();
    let (key, name) = (wide(key), wide("Path"));
    let flags = RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND;
    let mut buf = vec![0u16; 1024];
    let mut kind = 0u32;
    loop {
        let mut len = (buf.len() * 2) as u32;
        // SAFETY: valid NUL-terminated strings; `buf` holds `len` bytes.
        let rc = unsafe {
            RegGetValueW(
                hive,
                key.as_ptr(),
                name.as_ptr(),
                flags,
                &mut kind,
                buf.as_mut_ptr().cast(),
                &mut len,
            )
        };
        if rc == ERROR_MORE_DATA {
            buf.resize((len as usize).div_ceil(2) + 1, 0);
            continue;
        }
        if rc != ERROR_SUCCESS {
            return None;
        }
        buf.truncate(len as usize / 2);
        break;
    }
    let raw = &buf[..buf.iter().position(|&c| c == 0).unwrap_or(buf.len())];
    let value = if kind == REG_EXPAND_SZ {
        let src: Vec<u16> = raw.iter().copied().chain(Some(0)).collect();
        let mut out = vec![0u16; src.len() + 256];
        loop {
            // SAFETY: `src` is NUL-terminated; `out` holds `out.len()` characters.
            let n = unsafe {
                ExpandEnvironmentStringsW(src.as_ptr(), out.as_mut_ptr(), out.len() as u32)
            } as usize;
            if n == 0 {
                return None;
            }
            if n <= out.len() {
                // `n` counts the terminating NUL.
                break String::from_utf16_lossy(&out[..n - 1]);
            }
            out.resize(n, 0);
        }
    } else {
        String::from_utf16_lossy(raw)
    };
    (!value.is_empty()).then_some(value)
}

/// `USER` and `LOGNAME` to set when they are missing or empty: the one present, else `lookup()`.
#[cfg(unix)]
fn missing_user_vars(
    user: Option<&str>,
    logname: Option<&str>,
    lookup: impl FnOnce() -> Option<String>,
) -> Vec<(&'static str, String)> {
    let user = user.filter(|v| !v.trim().is_empty());
    let logname = logname.filter(|v| !v.trim().is_empty());
    if user.is_some() && logname.is_some() {
        return Vec::new();
    }
    let Some(name) = user.or(logname).map(str::to_string).or_else(lookup) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    if user.is_none() {
        out.push(("USER", name.clone()));
    }
    if logname.is_none() {
        out.push(("LOGNAME", name));
    }
    out
}

/// Name of the user running the daemon (`id -un`).
#[cfg(unix)]
fn current_user_name() -> Option<String> {
    let out = Command::new("/usr/bin/id")
        .arg("-un")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let name = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (out.status.success() && !name.is_empty()).then_some(name)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn home_is_set_from_the_profile_only_when_missing_or_empty() {
        use std::ffi::{OsStr, OsString};
        let profile = Some(OsStr::new(r"C:\Users\Jean Dupont"));
        let want = Some(OsString::from(r"C:\Users\Jean Dupont"));
        assert_eq!(home_to_set(None, profile), want);
        assert_eq!(home_to_set(Some(OsStr::new("")), profile), want);
        assert_eq!(home_to_set(Some(OsStr::new(r"D:\home")), profile), None);
        assert_eq!(home_to_set(Some(OsStr::new("/c/Users/x")), profile), want);
        assert_eq!(home_to_set(None, None), None);
        assert_eq!(home_to_set(None, Some(OsStr::new(""))), None);
    }

    #[cfg(unix)]
    #[test]
    fn merge_keeps_order_and_dedups() {
        assert_eq!(
            merge_paths(&["/usr/bin:/bin", "/a:/usr/bin", "", "/b:/a"]),
            "/usr/bin:/bin:/a:/b"
        );
    }

    #[cfg(windows)]
    #[test]
    fn windows_path_enrich_adds_npm_dir_once() {
        let appdata = r"C:\Users\Jean Dupont\AppData\Roaming";
        let local = r"C:\Users\Jean Dupont\AppData\Local";
        let profile = r"C:\Users\Jean Dupont";
        let current = r"C:\Windows\system32;C:\Windows";
        let user = r"C:\Users\Jean Dupont\AppData\Roaming\npm;C:\Tools";
        // Node installed for everyone after the session began.
        let machine = r"C:\Windows\system32;C:\Program Files\nodejs\";
        let registry = [Some(machine.to_string()), Some(user.to_string())];
        let merged = windows_path(
            current,
            Some(appdata),
            Some(local),
            Some(profile),
            &registry,
        );
        assert_eq!(
            merged,
            [
                r"C:\Windows\system32",
                r"C:\Windows",
                r"C:\Program Files\nodejs\",
                r"C:\Users\Jean Dupont\AppData\Roaming\npm",
                r"C:\Tools",
                r"C:\Users\Jean Dupont\AppData\Local\Programs\claude",
                r"C:\Users\Jean Dupont\.local\bin",
            ]
            .join(";")
        );
        // Already there under another case or with a trailing backslash: not added again.
        let again = windows_path(
            r"c:\users\jean dupont\appdata\roaming\NPM\;C:\Windows",
            Some(appdata),
            None,
            None,
            &[None, None],
        );
        assert_eq!(
            again,
            r"c:\users\jean dupont\appdata\roaming\NPM\;C:\Windows"
        );
        // Idempotent.
        assert_eq!(
            windows_path(
                &merged,
                Some(appdata),
                Some(local),
                Some(profile),
                &registry
            ),
            merged
        );
        assert_eq!(merged.matches(r"\npm").count(), 1);
    }

    /// The real machine PATH is read as an ordinary account and is not empty.
    #[cfg(windows)]
    #[test]
    fn the_machine_path_is_read_from_the_registry_windows() {
        let path = registry_path(HKEY_LOCAL_MACHINE, MACHINE_ENV_KEY).unwrap();
        assert!(path.to_lowercase().contains("system32"), "{path}");
        assert!(!path.contains('%'), "expanded: {path}");
    }

    /// A throwaway `HKCU\Software\...` key, deleted with everything under it when dropped.
    #[cfg(windows)]
    struct TestKey(String);

    #[cfg(windows)]
    impl TestKey {
        fn new() -> Self {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            Self(format!(
                r"Software\FondationTest-{}-{nanos}",
                std::process::id()
            ))
        }

        /// Writes `Path` with type `kind` and the UTF-16 bytes of `data` (no NUL added).
        fn set_path(&self, kind: u32, data: &str) {
            use windows_sys::Win32::Foundation::ERROR_SUCCESS;
            use windows_sys::Win32::System::Registry::{
                HKEY, HKEY_CURRENT_USER, KEY_SET_VALUE, REG_OPTION_NON_VOLATILE, RegCloseKey,
                RegCreateKeyExW, RegSetValueExW,
            };
            let wide = |s: &str| s.encode_utf16().chain(Some(0)).collect::<Vec<u16>>();
            let (key, name) = (wide(&self.0), wide("Path"));
            let bytes: Vec<u8> = data.encode_utf16().flat_map(u16::to_le_bytes).collect();
            let mut h: HKEY = std::ptr::null_mut();
            // SAFETY: valid strings and out pointer; the key is closed below.
            unsafe {
                assert_eq!(
                    RegCreateKeyExW(
                        HKEY_CURRENT_USER,
                        key.as_ptr(),
                        0,
                        std::ptr::null(),
                        REG_OPTION_NON_VOLATILE,
                        KEY_SET_VALUE,
                        std::ptr::null(),
                        &mut h,
                        std::ptr::null_mut(),
                    ),
                    ERROR_SUCCESS
                );
                assert_eq!(
                    RegSetValueExW(
                        h,
                        name.as_ptr(),
                        0,
                        kind,
                        bytes.as_ptr(),
                        bytes.len() as u32
                    ),
                    ERROR_SUCCESS
                );
                RegCloseKey(h);
            }
        }
    }

    #[cfg(windows)]
    impl Drop for TestKey {
        fn drop(&mut self) {
            use windows_sys::Win32::System::Registry::{HKEY_CURRENT_USER, RegDeleteTreeW};
            let key: Vec<u16> = self.0.encode_utf16().chain(Some(0)).collect();
            // SAFETY: valid NUL-terminated key name.
            unsafe { RegDeleteTreeW(HKEY_CURRENT_USER, key.as_ptr()) };
        }
    }

    #[cfg(windows)]
    #[test]
    fn registry_path_reads_sz_and_expands_expand_sz() {
        use windows_sys::Win32::System::Registry::{REG_EXPAND_SZ, REG_SZ};
        let env = |k: &str| std::env::var(k).unwrap();
        let key = TestKey::new();
        assert_eq!(
            registry_path(HKEY_CURRENT_USER, &key.0),
            None,
            "no value yet"
        );

        // REG_SZ, with bytes after a NUL (and no NUL at the end): cut at the first NUL.
        key.set_path(REG_SZ, "C:\\Tools;C:\\Zoé bin\0garbage");
        assert_eq!(
            registry_path(HKEY_CURRENT_USER, &key.0).as_deref(),
            Some(r"C:\Tools;C:\Zoé bin")
        );

        // REG_EXPAND_SZ that grows: `%ProgramFiles%` is longer once expanded.
        let grows = r"%ProgramFiles%\a;%ProgramFiles%\b";
        key.set_path(REG_EXPAND_SZ, &format!("{grows}\0"));
        let pf = env("ProgramFiles");
        assert_eq!(
            registry_path(HKEY_CURRENT_USER, &key.0),
            Some(format!(r"{pf}\a;{pf}\b"))
        );

        // REG_EXPAND_SZ that shrinks: `%SystemDrive%` is `C:`.
        key.set_path(REG_EXPAND_SZ, "%SystemDrive%\\tools\0");
        assert_eq!(
            registry_path(HKEY_CURRENT_USER, &key.0),
            Some(format!(r"{}\tools", env("SystemDrive")))
        );

        // Longer than the first buffer.
        let long = vec![r"C:\x\long folder"; 200].join(";");
        key.set_path(REG_SZ, &long);
        assert_eq!(registry_path(HKEY_CURRENT_USER, &key.0), Some(long));
        let name = key.0.clone();
        drop(key);
        assert_eq!(
            registry_path(HKEY_CURRENT_USER, &name),
            None,
            "the key is deleted"
        );
    }

    #[cfg(unix)]
    #[test]
    fn user_vars_are_filled_only_when_missing() {
        assert!(missing_user_vars(Some("q"), Some("q"), || panic!("no lookup")).is_empty());
        assert_eq!(
            missing_user_vars(Some("q"), None, || panic!("no lookup")),
            vec![("LOGNAME", "q".to_string())]
        );
        assert_eq!(
            missing_user_vars(None, Some(""), || Some("me".into())),
            vec![("USER", "me".to_string()), ("LOGNAME", "me".to_string())]
        );
        assert!(missing_user_vars(None, None, || None).is_empty());
    }

    #[cfg(unix)]
    #[test]
    fn parse_ignores_shell_noise() {
        let out = format!("welcome!\n{MARK}/x:/y{MARK}\nbye");
        assert_eq!(parse_marked(&out).as_deref(), Some("/x:/y"));
        assert_eq!(parse_marked("no marker"), None);
        assert_eq!(parse_marked(&format!("{MARK}{MARK}")), None);
    }
}
