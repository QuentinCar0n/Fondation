//! The filter of a thread list by environment (`ThreadEnvironmentScope.swift`). A thread belongs to
//! the environment whose daemon listed it.

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct EnvironmentOption {
    pub id: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct EnvironmentFilter {
    /// None: every environment.
    pub environment_id: Option<String>,
    /// Text of the chip.
    pub label: String,
}

/// The filter to use now. A choice that is no longer offered (its machine was unpaired) is dropped,
/// so the list does not stay empty because of something the user cannot see. A thread passes when
/// `environment_id` is none, or is the one of its environment.
#[uniffi::export]
pub fn environment_filter(
    chosen_id: Option<String>,
    options: Vec<EnvironmentOption>,
) -> EnvironmentFilter {
    let chosen = options
        .into_iter()
        .find(|o| Some(&o.id) == chosen_id.as_ref());
    match chosen {
        Some(o) => EnvironmentFilter {
            environment_id: Some(o.id),
            label: o.name,
        },
        None => EnvironmentFilter {
            environment_id: None,
            label: "All environments".into(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The cases of `ThreadEnvironmentScopeTests`.
    #[test]
    fn a_choice_no_longer_offered_falls_back_to_all() {
        let filter = |id: Option<&str>| {
            let here = EnvironmentOption {
                id: "env-mac".into(),
                name: "Studio Mac".into(),
            };
            let f = environment_filter(id.map(Into::into), vec![here]);
            (f.environment_id, f.label)
        };
        let all = (None, "All environments".to_string());
        assert_eq!(filter(None), all);
        assert_eq!(filter(Some("env-old")), all);
        assert_eq!(
            filter(Some("env-mac")),
            (Some("env-mac".into()), "Studio Mac".into())
        );
    }
}
