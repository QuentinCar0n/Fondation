//! Sign-in forms: finding one, and typing a saved login into it.

use serde_json::{Value, json};

use crate::page::Page;

/// A form that signs in: exactly one visible password field, and not one that sets a new
/// password.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoginForm {
    /// An empty field for the user name goes with it.
    pub username: bool,
    /// `https://app.example.com`, as the page has it now.
    pub origin: String,
}

/// Finds the fields again on each call: `step` is `look`, `username` or `password`. The last two
/// also put the cursor in the field and select what it holds, only on a page of `origin`.
const SCRIPT: &str = r#"((step, origin) => {
  const visible = (el) => {
    const r = el.getBoundingClientRect(), s = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none';
  };
  const inputs = Array.from(document.querySelectorAll('input')).filter(i => visible(i) && !i.disabled && !i.readOnly);
  const passwords = inputs.filter(i => i.type === 'password');
  if (passwords.length !== 1 || /new-password/.test(passwords[0].autocomplete || '')) return null;
  const password = passwords[0];
  const near = inputs.filter(i => ['text', 'email', 'tel', ''].includes(i.type) && i.form === password.form
    && (i.compareDocumentPosition(password) & Node.DOCUMENT_POSITION_FOLLOWING));
  const username = near.find(i => /username|email/.test(i.autocomplete || '')) || near[near.length - 1];
  if (step === 'look') return { username: !!username && !username.value, origin: location.origin };
  const field = step === 'username' ? username : password;
  if (!field || location.origin !== origin) return null;
  field.focus();
  field.select();
  return document.activeElement === field;
})"#;

impl Page {
    async fn login_step(&self, step: &str, origin: &str) -> Result<Value, String> {
        self.evaluate(
            &format!("{SCRIPT}({}, {})", json!(step), json!(origin)),
            false,
        )
        .await
    }

    /// The sign-in form of the page, or `None` when it has none or it is not clear which.
    pub async fn login_form(&self) -> Result<Option<LoginForm>, String> {
        let v = self.login_step("look", "").await?;
        Ok(v["origin"].as_str().map(|origin| LoginForm {
            username: v["username"] == true,
            origin: origin.into(),
        }))
    }

    /// Types a login into `form`. Refused when the page is no longer the one it was found on.
    /// The values are typed, never returned.
    pub async fn fill_login(
        &self,
        form: &LoginForm,
        username: Option<&str>,
        password: &str,
    ) -> Result<(), String> {
        for (step, value) in [("username", username), ("password", Some(password))] {
            let Some(value) = value else { continue };
            if self.login_step(step, &form.origin).await? != json!(true) {
                return Err("The sign-in form is gone.".into());
            }
            self.insert_text(value).await?;
        }
        Ok(())
    }
}
