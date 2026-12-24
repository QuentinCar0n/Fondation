//! Which saved item a request is about. A site match needs the exact registrable domain; every
//! other hint is a doubt the user settles.

use std::collections::BTreeSet;

use super::site::Site;
use super::types::{Ask, FieldKind, ItemKind, SavedItem};

/// `OpenAI API key` and `OPENAI_API_KEY` are the same name.
pub(super) fn normal(name: &str) -> String {
    name.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
        .collect::<Vec<_>>()
        .join("_")
}

/// Words that say what a secret is, not which service it is for.
const GENERIC: [&str; 36] = [
    "a",
    "access",
    "account",
    "an",
    "and",
    "api",
    "app",
    "code",
    "com",
    "credential",
    "credentials",
    "for",
    "id",
    "in",
    "io",
    "key",
    "keys",
    "log",
    "login",
    "my",
    "net",
    "of",
    "on",
    "org",
    "pass",
    "password",
    "secret",
    "secrets",
    "sign",
    "signin",
    "the",
    "to",
    "token",
    "user",
    "username",
    "www",
];

/// The words of a name that say which service it is for.
fn words(name: &str) -> BTreeSet<String> {
    normal(name)
        .split('_')
        .filter(|w| !w.is_empty() && !GENERIC.contains(w))
        .map(str::to_string)
        .collect()
}

/// `Supabase access token` and `SUPABASE_PROD_KEY`: every such word of one name is in the other.
fn near(a: &BTreeSet<String>, b: &BTreeSet<String>) -> bool {
    !a.is_empty() && !b.is_empty() && (a.is_subset(b) || b.is_subset(a))
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Matched {
    /// Positions of the items that are what was asked for.
    pub certain: Vec<usize>,
    /// Positions of items that may be it: the user picks.
    pub doubtful: Vec<usize>,
    /// Title of the item the requester named, saved for another site.
    pub other_site: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Fit {
    No,
    /// Only the user can tell: a token kept in a field of a login.
    Doubt,
    Maybe,
    Yes,
}

/// Whether an item of `kind` holds one of the wanted secret fields.
fn fit(item: ItemKind, ask: &Ask) -> Fit {
    ask.fields
        .iter()
        .filter(|f| f.secret || f.kind == FieldKind::Username)
        .map(|f| match (item, f.kind) {
            (_, FieldKind::OneTimeCode) => Fit::No,
            (ItemKind::Login, FieldKind::Username | FieldKind::Password) => Fit::Yes,
            (ItemKind::Login, FieldKind::Token) => Fit::Doubt,
            (ItemKind::Password, FieldKind::Password) => Fit::Yes,
            (ItemKind::Password, FieldKind::Username) => Fit::No,
            (ItemKind::Token, FieldKind::Token) => Fit::Yes,
            (ItemKind::Token, FieldKind::Password | FieldKind::Username) => Fit::No,
            (ItemKind::Single, FieldKind::Username) => Fit::No,
            (ItemKind::Single, _) => Fit::Yes,
            _ => Fit::Maybe,
        })
        .max()
        .unwrap_or(Fit::No)
}

pub(super) fn matches(ask: &Ask, items: &[&SavedItem]) -> Matched {
    let mut out = Matched::default();
    let sites: Vec<Vec<Site>> = items.iter().map(|i| i.parsed_sites()).collect();
    let on_site = |i: usize| {
        ask.site
            .as_ref()
            .is_some_and(|want| sites[i].iter().any(|s| s.same_as(want)))
    };

    if let Some(named) = &ask.item {
        // An id is exact; a title is compared without case.
        let wanted = named.trim().to_lowercase();
        for (i, item) in items.iter().enumerate() {
            if item.id != named.trim() && item.title.trim().to_lowercase() != wanted {
                continue;
            }
            if ask.site.is_some() && !sites[i].is_empty() && !on_site(i) {
                out.other_site.get_or_insert_with(|| item.title.clone());
            } else if ask.site.is_some() && sites[i].is_empty() {
                // Nothing says which site it is for.
                out.doubtful.push(i);
            } else {
                out.certain.push(i);
            }
        }
        if out != Matched::default() {
            return out;
        }
    }

    // No item has the name that was given: what follows is a guess of its own, for the user.
    let guess = ask.item.is_some();
    let asked: Vec<&String> = ask.names.iter().chain(&ask.item).collect();
    let names: Vec<String> = asked
        .iter()
        .map(|n| normal(n))
        .filter(|n| !n.is_empty())
        .collect();
    let mut services: Vec<_> = asked.iter().map(|n| words(n)).collect();
    if let Some(site) = &ask.site {
        services.push(words(site.label()));
    }
    let mut close = Vec::new();
    for (i, item) in items.iter().enumerate() {
        let fit = fit(item.kind, ask);
        if fit == Fit::No {
            continue;
        }
        let same_name = names.contains(&normal(&item.title));
        let title = words(&item.title);
        let is_near = same_name || services.iter().any(|s| near(s, &title));
        if ask.site.is_some() {
            if on_site(i) {
                if fit == Fit::Yes && !guess {
                    out.certain.push(i);
                } else {
                    out.doubtful.push(i);
                }
            } else if sites[i].is_empty() && is_near {
                // The right name, but nothing says which site it is for.
                close.push((!same_name, i));
            }
        } else if same_name && fit > Fit::Doubt && !guess {
            out.certain.push(i);
        } else if is_near {
            close.push((!same_name, i));
        }
    }
    // The same name comes before a name that is only close.
    close.sort();
    out.doubtful.extend(close.into_iter().map(|(_, i)| i));
    out
}

/// Which wanted field the single value of a vault entry answers: the one with its name, else
/// the only one that can be a stored secret.
pub fn single_value_field<'a>(
    title: &str,
    fields: &'a [super::WantedField],
) -> Option<&'a super::WantedField> {
    let title = normal(title);
    let usable =
        |f: &&super::WantedField| !matches!(f.kind, FieldKind::Username | FieldKind::OneTimeCode);
    if let Some(f) = fields
        .iter()
        .filter(usable)
        .find(|f| normal(&f.name) == title || normal(&f.label) == title)
    {
        return Some(f);
    }
    let mut secret = fields.iter().filter(usable).filter(|f| f.secret);
    match (secret.next(), secret.next()) {
        (Some(only), None) => Some(only),
        _ => None,
    }
}
