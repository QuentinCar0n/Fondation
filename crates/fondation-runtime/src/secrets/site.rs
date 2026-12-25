//! The site of a page or of a saved item, compared on its exact registrable domain.

use reqwest::Url;

/// Where a saved login belongs. Two sites are the same only when both have the same registrable
/// domain under a known public suffix (`app.supabase.com` and `supabase.com`, never
/// `a.github.io` and `b.github.io`), or, for a local name or an address, the same host and port.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Site {
    /// Host as shown to the user (`app.supabase.com`, `127.0.0.1:3000`).
    pub host: String,
    key: String,
    secure: bool,
}

impl Site {
    /// A web address or a bare host, as password managers store both. `None` for anything else.
    pub fn parse(address: &str) -> Option<Self> {
        let address = address.trim();
        let url = if address.contains("://") {
            Url::parse(address).ok()?
        } else {
            Url::parse(&format!("https://{address}")).ok()?
        };
        if !matches!(url.scheme(), "http" | "https") {
            return None;
        }
        let name = url.host_str()?.trim_end_matches('.').to_ascii_lowercase();
        if name.is_empty() {
            return None;
        }
        let with_port = match url.port() {
            Some(p) => format!("{name}:{p}"),
            None => name.clone(),
        };
        let local = is_local(&url, &name);
        let registrable = (!local)
            .then(|| psl::domain(name.as_bytes()))
            .flatten()
            .filter(|d| d.suffix().is_known())
            .and_then(|d| std::str::from_utf8(d.as_bytes()).ok())
            .map(str::to_string);
        Some(Self {
            key: registrable.unwrap_or_else(|| with_port.clone()),
            host: with_port,
            secure: local || url.scheme() == "https",
        })
    }

    /// What two addresses of the same site share, and what an approval is bound to.
    pub fn key(&self) -> &str {
        &self.key
    }

    /// The name of the site without its public suffix: `supabase` for `app.supabase.com`. Empty for
    /// an address.
    pub fn label(&self) -> &str {
        match self.key.split_once('.') {
            Some((name, _)) if name.parse::<u8>().is_err() => name,
            _ => "",
        }
    }

    pub fn same_as(&self, other: &Site) -> bool {
        self.key == other.key
    }

    /// HTTPS, or a page of this computer: the only pages a saved password is typed into.
    pub fn secure(&self) -> bool {
        self.secure
    }
}

/// The hosts of these sites, each one once, for a card.
pub fn hosts(sites: &[Site]) -> String {
    let mut hosts: Vec<&str> = Vec::new();
    for site in sites {
        if !hosts.contains(&site.host.as_str()) {
            hosts.push(&site.host);
        }
    }
    hosts.join(", ")
}

fn is_local(url: &Url, name: &str) -> bool {
    if name == "localhost" || name.ends_with(".localhost") {
        return true;
    }
    // `host_str` keeps the brackets of an IPv6 address.
    url.host_str()
        .map(|h| h.trim_matches(['[', ']']))
        .and_then(|h| h.parse::<std::net::IpAddr>().ok())
        .is_some_and(|ip| ip.is_loopback())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn same(a: &str, b: &str) -> bool {
        Site::parse(a).unwrap().same_as(&Site::parse(b).unwrap())
    }

    #[test]
    fn matches_on_the_registrable_domain_only() {
        assert!(same("https://app.supabase.com/sign-in", "supabase.com"));
        assert!(same(
            "https://WWW.Example.co.uk",
            "https://example.co.uk./x"
        ));
        assert!(!same("https://supabase.com.evil.example", "supabase.com"));
        assert!(!same("https://notsupabase.com", "supabase.com"));
        assert!(!same("https://a.co.uk", "https://b.co.uk"));
        assert!(!same("https://alice.github.io", "https://bob.github.io"));
        // The user name part of an address is not its host.
        assert!(!same("https://supabase.com@evil.com/", "supabase.com"));
    }

    #[test]
    fn local_names_and_addresses_match_exactly() {
        assert!(same("http://127.0.0.1:3000/a", "http://127.0.0.1:3000"));
        assert!(!same("http://127.0.0.1:3000", "http://127.0.0.1:4000"));
        assert!(!same("http://10.0.0.1", "http://20.0.0.1"));
        assert!(!same(
            "http://nas.home.internal",
            "http://router.home.internal"
        ));
    }

    #[test]
    fn the_label_is_the_name_before_the_public_suffix() {
        let label = |a: &str| Site::parse(a).unwrap().label().to_string();
        assert_eq!(label("https://app.supabase.com/sign-in"), "supabase");
        assert_eq!(label("https://login.example.co.uk"), "example");
        assert_eq!(label("https://alice.github.io"), "alice");
        assert_eq!(label("http://127.0.0.1:3000"), "");
        assert_eq!(label("http://localhost:3000"), "");
    }

    #[test]
    fn plain_http_is_not_secure_outside_this_computer() {
        assert!(!Site::parse("http://supabase.com").unwrap().secure());
        assert!(Site::parse("https://supabase.com").unwrap().secure());
        assert!(Site::parse("http://localhost:3000").unwrap().secure());
        assert!(Site::parse("http://[::1]:3000").unwrap().secure());
        assert!(!Site::parse("http://192.168.1.4").unwrap().secure());
        assert!(Site::parse("file:///etc/passwd").is_none());
        assert!(Site::parse("").is_none());
    }
}
