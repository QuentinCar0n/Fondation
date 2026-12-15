//! Custom models of a provider instance (T3 ProviderModelsSection "Add custom model").
//!
//! The settings apps save the slugs in the KV row `provider-models.<instance_id>`. The daemon
//! appends them to the instance's reported models, so every model picker (Mac, iOS, composer)
//! offers them. Validation follows T3: a slug is required, at most `MAX_CUSTOM_MODEL_LENGTH`
//! characters, and must not duplicate a built-in model.

use fondation_protocol::ModelDescriptor;

/// T3 `MAX_CUSTOM_MODEL_LENGTH` (apps/web/src/modelSelection.ts).
pub const MAX_CUSTOM_MODEL_LENGTH: usize = 256;

pub fn custom_models_key(instance_id: &str) -> String {
    format!("provider-models.{instance_id}")
}

/// Why a slug cannot be added, with T3's messages; `Ok` carries the trimmed slug.
pub fn validate_custom_model(slug: &str, built_in: &[ModelDescriptor]) -> Result<String, String> {
    let s = slug.trim();
    if s.is_empty() {
        return Err("Enter a model slug.".into());
    }
    if s.chars().count() > MAX_CUSTOM_MODEL_LENGTH {
        return Err(format!(
            "Model slugs must be {MAX_CUSTOM_MODEL_LENGTH} characters or less."
        ));
    }
    if built_in.iter().any(|m| m.id == s) {
        return Err("That model is already built in.".into());
    }
    Ok(s.to_string())
}

/// Built-in models followed by the valid custom slugs, without duplicates.
pub fn with_custom_models(
    mut models: Vec<ModelDescriptor>,
    custom: &[String],
) -> Vec<ModelDescriptor> {
    let built_in = models.clone();
    for slug in custom {
        let Ok(id) = validate_custom_model(slug, &built_in) else {
            continue;
        };
        if models.iter().any(|m| m.id == id) {
            continue;
        }
        models.push(ModelDescriptor {
            label: id.clone(),
            id,
            ..Default::default()
        });
    }
    models
}

#[cfg(test)]
mod tests {
    use super::*;

    fn m(id: &str) -> ModelDescriptor {
        ModelDescriptor {
            id: id.into(),
            label: id.into(),
            ..Default::default()
        }
    }

    #[test]
    fn validates_like_t3() {
        let built = [m("gpt-5")];
        assert_eq!(
            validate_custom_model("  ", &built).unwrap_err(),
            "Enter a model slug."
        );
        assert_eq!(
            validate_custom_model("gpt-5", &built).unwrap_err(),
            "That model is already built in."
        );
        let long = "x".repeat(MAX_CUSTOM_MODEL_LENGTH + 1);
        assert_eq!(
            validate_custom_model(&long, &built).unwrap_err(),
            "Model slugs must be 256 characters or less."
        );
        assert_eq!(
            validate_custom_model(" my/model ", &built).unwrap(),
            "my/model"
        );
    }

    #[test]
    fn appends_valid_custom_models_once() {
        let out = with_custom_models(
            vec![m("gpt-5")],
            &[
                "gpt-5".into(),
                "local/llama".into(),
                "local/llama".into(),
                "".into(),
            ],
        );
        let ids: Vec<_> = out.iter().map(|x| x.id.as_str()).collect();
        assert_eq!(ids, ["gpt-5", "local/llama"]);
        assert_eq!(out[1].label, "local/llama");
        assert_eq!(
            custom_models_key("codex-default"),
            "provider-models.codex-default"
        );
    }
}
