//! `model:<instance>/<model>` in a text becomes a link (`MarkdownModelReferences.swift`).

use super::ProviderInfo;
use crate::logic::{percent, swift};

/// Scheme of the internal links; the link policy lets it through.
pub const MODEL_LINK_SCHEME: &str = "fondation-model";
const PREFIX: &str = "model:";

/// A reference in a text. Offsets are UTF-16 units.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModelMention {
    pub start: u32,
    pub end: u32,
    /// `model:<instance>/<model>`.
    pub source: String,
    /// The internal link that carries it.
    pub url: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModelReference {
    pub source: String,
    pub instance_id: String,
    pub model: String,
    /// Name of the model when the machine lists it, else its id. Title of the alert.
    pub label: String,
    /// Body of the alert: the provider, then the source.
    pub details: String,
}

/// Length of the token at the start of `s`, which starts with `model:`.
fn token_len(s: &str) -> Option<usize> {
    let run = |from: usize, extra: &str| {
        s[from..]
            .bytes()
            .take_while(|b| b.is_ascii_alphanumeric() || extra.as_bytes().contains(b))
            .count()
    };
    let instance = run(PREFIX.len(), "._-");
    let slash = PREFIX.len() + instance;
    if instance == 0 || s.as_bytes().get(slash) != Some(&b'/') {
        return None;
    }
    let start = slash + 1;
    let model = &s[start..start + run(start, "._:-")];
    // The last character is a letter, a digit or `_`: a period ends the sentence.
    let model = model.trim_end_matches(['.', ':', '-']);
    (!model.is_empty()).then(|| start + model.len())
}

#[uniffi::export]
pub fn model_mentions(text: String) -> Vec<ModelMention> {
    let mut out = Vec::new();
    let (mut from, mut units) = (0, 0);
    while let Some(i) = text[from..].find(PREFIX) {
        let at = from + i;
        units += swift::utf16_len(&text[from..at]);
        let before = text[..at].chars().next_back();
        let glued = before.is_some_and(|c| c.is_alphanumeric() || c == '_' || c == '/');
        let len = token_len(&text[at..]).filter(|_| !glued);
        if let Some(len) = len {
            let source = &text[at..at + len];
            out.push(ModelMention {
                start: units,
                end: units + len as u32,
                source: source.into(),
                url: format!("{MODEL_LINK_SCHEME}://ref?s={source}"),
            });
        }
        let step = len.unwrap_or(PREFIX.len());
        units += step as u32;
        from = at + step;
    }
    out
}

/// The source an internal link carries; `None` for another link.
#[uniffi::export]
pub fn model_reference_source(url: String) -> Option<String> {
    let rest = url.strip_prefix(MODEL_LINK_SCHEME)?;
    rest.starts_with(':')
        .then(|| percent::query_value(&url, "s"))
        .flatten()
}

#[uniffi::export]
pub fn resolve_model_reference(
    source: String,
    providers: Vec<ProviderInfo>,
) -> Option<ModelReference> {
    let (instance, model) = source.strip_prefix(PREFIX)?.split_once('/')?;
    if instance.is_empty() || model.is_empty() {
        return None;
    }
    let provider = providers.iter().find(|p| p.instance_id == instance);
    let known = provider.and_then(|p| p.models.iter().find(|m| m.id == model));
    let provider_label = provider.map_or(instance, |p| &p.label);
    Some(ModelReference {
        instance_id: instance.into(),
        model: model.into(),
        label: known.map_or(model, |m| &m.label).into(),
        details: format!("{provider_label}\n{source}"),
        source,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::models::small::tests::providers;

    /// Written from `MarkdownModelReferences.mentions`.
    #[test]
    fn tokens_are_found_in_a_text() {
        let text = "😀 use model:claude-default/claude-opus-5-5. or (model:a/b:free) xmodel:a/b /model:a/b model:/x model:a/. model:a/b/c";
        let m = model_mentions(text.into());
        let sources: Vec<&str> = m.iter().map(|m| m.source.as_str()).collect();
        assert_eq!(
            sources,
            [
                "model:claude-default/claude-opus-5-5",
                "model:a/b:free",
                "model:a/b"
            ]
        );
        let units: Vec<u16> = text.encode_utf16().collect();
        for x in &m {
            let part = &units[x.start as usize..x.end as usize];
            assert_eq!(String::from_utf16(part).unwrap(), x.source);
            assert_eq!(
                model_reference_source(x.url.clone()).as_deref(),
                Some(x.source.as_str())
            );
        }
        assert_eq!(
            model_reference_source("https://x/?s=model:a/b".into()),
            None
        );
    }

    #[test]
    fn references_take_the_names_of_the_machine() {
        let r = |s: &str| resolve_model_reference(s.into(), providers());
        let known = r("model:opencode-acp/azure/gpt-6-sol").unwrap();
        assert_eq!(known.label, "GPT-6 Sol");
        assert_eq!(known.details, "Work\nmodel:opencode-acp/azure/gpt-6-sol");
        let other = r("model:gone/m").unwrap();
        assert_eq!(
            (other.label.as_str(), other.details.as_str()),
            ("m", "gone\nmodel:gone/m")
        );
        assert_eq!(r("model:/m"), None);
        assert_eq!(r("gone/m"), None);
    }
}
