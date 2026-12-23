//! The product behind a provider, for its logo (`ProviderBrand.swift`). Every ACP instance has
//! the driver `acp`: the brand comes from the machine, else from the id or the name.

use std::collections::HashMap;
use std::sync::{Arc, RwLock};

use super::ProviderInfo;
use crate::logic::settings::providers::provider_initials;
use crate::logic::swift;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProviderBrand {
    Claude,
    Codex,
    Antigravity,
    Opencode,
    Gemini,
    Kiro,
    Pi,
    Grok,
    Qwen,
    Goose,
    Cursor,
    Kimi,
    Muse,
}

use ProviderBrand as B;

/// Text looked for in a hint, in this order.
const TEXTS: [(&str, B); 14] = [
    ("opencode", B::Opencode),
    ("gemini", B::Gemini),
    ("kiro", B::Kiro),
    ("claude", B::Claude),
    ("anthropic", B::Claude),
    ("codex", B::Codex),
    ("openai", B::Codex),
    ("antigravity", B::Antigravity),
    ("grok", B::Grok),
    ("qwen", B::Qwen),
    ("goose", B::Goose),
    ("cursor", B::Cursor),
    ("kimi", B::Kimi),
    ("muse", B::Muse),
];

fn exact(h: &str) -> Option<B> {
    if h == "pi" {
        return Some(B::Pi);
    }
    TEXTS
        .iter()
        .find(|t| t.0 == h && !matches!(h, "anthropic" | "openai"))
        .map(|t| t.1)
}

fn from_text(h: &str) -> Option<B> {
    if let Some(t) = TEXTS.iter().find(|t| h.contains(t.0)) {
        return Some(t.1);
    }
    if h == "agy" || h.starts_with("agy ") {
        return Some(B::Antigravity);
    }
    // `pi` as a whole word only: not `api`, not `pipeline`.
    let first = h
        .split(|c| !(swift::is_letter(c) || swift::is_number(c)))
        .find(|w| !w.is_empty());
    (first == Some("pi")).then_some(B::Pi)
}

/// Finds brands, and remembers the names of the machine's instances: one called "Work" keeps the
/// logo of its binary where only its name shows. One for the app.
#[derive(Default, uniffi::Object)]
pub struct ProviderBrands {
    known: RwLock<HashMap<String, ProviderBrand>>,
}

#[uniffi::export]
impl ProviderBrands {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Default::default()
    }

    /// The brand of the first hint it recognizes: brand of the machine, driver, instance id,
    /// binary or name.
    pub fn resolve(&self, hints: Vec<Option<String>>) -> Option<ProviderBrand> {
        let known = self.known.read().unwrap_or_else(|p| p.into_inner());
        hints.into_iter().flatten().find_map(|raw| {
            let h = swift::trim_spaces(&raw).to_lowercase();
            if h.is_empty() {
                return None;
            }
            exact(&h)
                .or_else(|| known.get(&h).copied())
                .or_else(|| from_text(&h))
        })
    }

    /// Replaces the names known, each time the list of providers comes.
    pub fn register(&self, providers: Vec<ProviderInfo>) {
        let mut map = HashMap::new();
        for p in providers {
            let driver = (p.driver_kind != "acp").then(|| p.driver_kind.clone());
            if let Some(b) = self.resolve(vec![p.brand, driver, Some(p.instance_id.clone())]) {
                map.insert(p.instance_id.to_lowercase(), b);
                map.insert(p.label.to_lowercase(), b);
            }
        }
        *self.known.write().unwrap_or_else(|p| p.into_inner()) = map;
    }
}

/// Initials drawn without a known brand: the name before its parenthesis (`Gemini CLI (ACP)`
/// gives `GC`). Below 14 points draw the first letter only.
#[uniffi::export]
pub fn provider_mark_initials(label: String) -> String {
    let base = label.split('(').next().unwrap_or_default();
    provider_initials(if swift::trim_spaces(base).is_empty() {
        label
    } else {
        base.into()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::models::small::tests::providers;

    #[test]
    fn resolves_brands_from_hints() {
        let brands = ProviderBrands::new();
        let r = |h: &[&str]| brands.resolve(h.iter().map(|s| Some(s.to_string())).collect());
        assert_eq!(r(&["acp", "OpenCode (ACP)"]), Some(B::Opencode));
        assert_eq!(r(&["gemini-acp"]), Some(B::Gemini));
        assert_eq!(r(&["kiro-cli"]), Some(B::Kiro));
        assert_eq!(r(&["Pi"]), Some(B::Pi));
        assert_eq!(r(&["pi agent"]), Some(B::Pi));
        assert_eq!(r(&["api-proxy"]), None);
        assert_eq!(r(&["agy 2"]), Some(B::Antigravity));
        assert_eq!(r(&["acp", "Muse"]), Some(B::Muse));
        assert_eq!(r(&["acp", " ", "My agent"]), None);
        assert_eq!(r(&["Work"]), None);
        brands.register(providers());
        assert_eq!(r(&["Work"]), Some(B::Opencode));
    }

    #[test]
    fn initials_drop_the_parenthesis() {
        for (label, text) in [("Gemini CLI (ACP)", "GC"), ("Muse", "MU"), ("(x y)", "XY")] {
            assert_eq!(provider_mark_initials(label.into()), text);
        }
    }
}
