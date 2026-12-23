//! Where a clone goes by the address it comes from (`AddProjectSheet.swift`).

/// "name" of an address or of `owner/name`; `None` when there is none.
#[uniffi::export]
pub fn clone_name(address: String) -> Option<String> {
    let t = address.trim().trim_matches('/');
    let last = t.rsplit(['/', ':']).find(|p| !p.is_empty())?;
    let name = last.strip_suffix(".git").unwrap_or(last);
    (!name.is_empty()).then(|| name.into())
}

/// The folders "host", "owner" of "Clone into host folders". `None` for an address without them, or one
/// that would leave the folder.
#[uniffi::export]
pub fn clone_host_folders(address: String) -> Option<Vec<String>> {
    let t = address.trim();
    let t = t.strip_suffix('/').unwrap_or(t);
    let t = t.strip_suffix(".git").unwrap_or(t);
    let path = if let Some((_, rest)) = t.split_once("://") {
        match (rest.find('@'), rest.find('/')) {
            (Some(at), Some(slash)) if at < slash => rest[at + 1..].to_string(),
            (Some(at), None) => rest[at + 1..].to_string(),
            _ => rest.to_string(),
        }
    } else if let Some((_, rest)) = t
        .split_once('@')
        .filter(|(u, r)| !u.contains(':') && r.contains(':'))
    {
        rest.replacen(':', "/", 1)
    } else if !t.contains(':') && t.split('/').filter(|p| !p.is_empty()).count() == 2 {
        format!("github.com/{t}")
    } else {
        return None;
    };
    let mut parts: Vec<String> = path
        .split('/')
        .filter(|p| !p.is_empty())
        .map(String::from)
        .collect();
    if parts.len() < 3 || parts.iter().any(|p| p == "." || p == "..") {
        return None;
    }
    // Windows takes no port in a name: "host:8443" is "host".
    if let Some((host, _)) = parts[0].clone().split_once(':') {
        parts[0] = host.into();
    }
    parts.pop();
    Some(parts)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_and_folders() {
        let name = |a: &str| clone_name(a.into());
        assert_eq!(
            name("https://github.com/o/repo.git").as_deref(),
            Some("repo")
        );
        assert_eq!(name("git@host:repo/").as_deref(), Some("repo"));
        assert_eq!(name(" / "), None);
        let folders = |a: &str| clone_host_folders(a.into()).map(|p| p.join("/"));
        let github = Some("github.com/o".to_string());
        for a in [
            "https://github.com/o/r.git",
            "https://user@github.com/o/r/",
            "git@github.com:o/r.git",
            "ssh://git@github.com/o/r",
            "o/r",
        ] {
            assert_eq!(folders(a), github, "{a}");
        }
        assert_eq!(folders("https://h:8443/g/s/r").as_deref(), Some("h/g/s"));
        for bad in ["https://h/r", "r", "https://h/../r/x", "C:/a/b"] {
            assert_eq!(folders(bad), None, "{bad}");
        }
    }
}
