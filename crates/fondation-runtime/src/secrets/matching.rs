//! Which saved item a request is about. A site match needs the exact registrable domain; every
//! other hint is a doubt the user settles.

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
            (ItemKind::Login, FieldKind::Token) => Fit::No,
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
    let sites: Vec<Vec<Site>> = items
        .iter()
        .map(|i| i.sites.iter().filter_map(|s| Site::parse(s)).collect())
        .collect();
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
            } else {
                out.certain.push(i);
            }
        }
        return out;
    }

    let names: Vec<String> = ask
        .names
        .iter()
        .map(|n| normal(n))
        .filter(|n| !n.is_empty())
        .collect();
    for (i, item) in items.iter().enumerate() {
        let fit = fit(item.kind, ask);
        if fit == Fit::No {
            continue;
        }
        let same_name = names.contains(&normal(&item.title));
        if ask.site.is_some() {
            if on_site(i) {
                if fit == Fit::Yes {
                    out.certain.push(i);
                } else {
                    out.doubtful.push(i);
                }
            } else if sites[i].is_empty() && same_name {
                // The right name, but nothing says which site it is for.
                out.doubtful.push(i);
            }
        } else if same_name {
            out.certain.push(i);
        }
    }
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
