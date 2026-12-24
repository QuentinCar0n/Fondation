//! Sign-in forms: finding one, and typing a saved login into it.

use serde_json::{Value, json};

use crate::page::Page;
use crate::scripts;

/// The form that signs in: exactly one visible password field, and not one that sets a new
/// password. It can be in a frame of the same origin or in an open web component. Next to other
/// forms like that, it is the only one with a user name.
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
  const forms = [];
  const read = (root) => {
    const inputs = Array.from(root.querySelectorAll('input')).filter(i => visible(i) && !i.disabled && !i.readOnly);
    const passwords = inputs.filter(i => i.type === 'password');
    for (const form of new Set(passwords.map(p => p.form))) {
      const own = passwords.filter(p => p.form === form);
      if (own.length !== 1 || /new-password/.test(own[0].autocomplete || '')) continue;
      const near = inputs.filter(i => ['text', 'email', 'tel', ''].includes(i.type) && i.form === form
        && (i.compareDocumentPosition(own[0]) & Node.DOCUMENT_POSITION_FOLLOWING));
      forms.push({ password: own[0], username: near.find(i => /username|email/.test(i.autocomplete || '')) || near[near.length - 1] });
    }
    for (const el of root.querySelectorAll('*')) {
      if (el.shadowRoot) read(el.shadowRoot);
      if (el.tagName !== 'IFRAME' || !visible(el)) continue;
      try { if (el.contentWindow.origin === window.origin) read(el.contentDocument); } catch (_) {}
    }
  };
  read(document);
  const named = forms.filter(f => f.username);
  const form = forms.length === 1 ? forms[0] : named.length === 1 ? named[0] : null;
  if (!form) return null;
  const { username, password } = form;
  if (step === 'look') return { username: !!username && !username.value, origin: location.origin };
  const field = step === 'username' ? username : password;
  if (!field || location.origin !== origin) return null;
  field.focus();
  field.select();
  return field.getRootNode().activeElement === field;
})"#;

impl Page {
    /// Puts the cursor where `type` writes: the target of `args`, else the field that has it.
    /// Refused when no text goes there.
    pub async fn focus_for_typing(&self, args: &Value) -> Result<(), String> {
        let locator = args["locator"].as_str().or(args["selector"].as_str());
        if let Some(loc) = locator {
            let (x, y, editable) = self.locate(loc).await?;
            if !editable {
                return Err(format!(
                    "Preview automation type requires an editable locator ({} characters).",
                    loc.len()
                ));
            }
            self.click_at(x, y, "left", 1).await?;
        } else if let (Some(x), Some(y)) = (args["x"].as_f64(), args["y"].as_f64()) {
            self.click_at(x, y, "left", 1).await?;
        }
        let editable = scripts::with_focused(
            "return !!e && (e.isContentEditable || ['INPUT', 'TEXTAREA'].includes(e.tagName));",
        );
        if self.evaluate(&editable, false).await? != json!(true) {
            return Err("Preview automation type requires an editable focused element.".into());
        }
        Ok(())
    }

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
