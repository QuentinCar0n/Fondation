//! Page scripts. They talk back through the `__fondationEmit` CDP binding.

/// Installed on every document. Native `<select>` menus never paint in a headless screencast, so a
/// press on one is turned into a `selectMenu` message (T3 `PreviewStreamSelectMenu`). The scan
/// reports what the page needs from a person (EXTRA Fondation: captcha, password, 2FA code).
pub const INIT_SCRIPT: &str = r#"
(() => {
  if (window.__fondation) return;
  const emit = (o) => { try { window.__fondationEmit && window.__fondationEmit(JSON.stringify(o)); } catch (_) {} };
  let selectSeq = 0;
  const F = window.__fondation = { selects: new Map(), lastScan: "" };
  document.addEventListener('mousedown', (ev) => {
    const el = ev.target && ev.target.closest ? ev.target.closest('select') : null;
    if (!el || el.multiple || el.disabled || (el.size && el.size > 1)) return;
    ev.preventDefault();
    el.focus();
    const id = 'sel' + (++selectSeq);
    F.selects.set(id, el);
    const r = el.getBoundingClientRect();
    emit({ kind: 'selectMenu', id, selectedIndex: el.selectedIndex,
      options: Array.from(el.options).map(o => ({ label: o.label || o.text, disabled: !!o.disabled })),
      x: r.left, y: r.top, width: r.width, height: r.height });
  }, true);
  F.answerSelect = (id, index) => {
    const el = F.selects.get(id);
    if (!el) return false;
    el.selectedIndex = index;
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    F.selects.delete(id);
    return true;
  };
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    const s = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none';
  };
  const CAPTCHA_SRC = /recaptcha|hcaptcha|challenges\.cloudflare\.com|turnstile|arkoselabs|funcaptcha|captcha/i;
  const CAPTCHA_SEL = '.g-recaptcha,.h-captcha,.cf-turnstile,[data-sitekey],[id*="captcha" i],[class*="captcha" i]';
  const OTP_NAME = /otp|2fa|totp|mfa|one.?time|verification.?code|security.?code|auth.?code/i;
  const OTP_TEXT = /verification code|two.?factor|2fa|authentication code|code de v[ée]rification|double authentification/i;
  F.scan = () => {
    const reasons = [];
    const frames = Array.from(document.querySelectorAll('iframe')).filter(f => CAPTCHA_SRC.test(f.src || '') || CAPTCHA_SRC.test(f.title || ''));
    const marks = Array.from(document.querySelectorAll(CAPTCHA_SEL)).filter(visible);
    if (frames.length || marks.length) reasons.push('captcha');
    const inputs = Array.from(document.querySelectorAll('input')).filter(visible);
    if (inputs.some(i => i.type === 'password')) reasons.push('password');
    if (inputs.some(i => i.autocomplete === 'one-time-code' || OTP_NAME.test(i.name || '') || OTP_NAME.test(i.id || ''))
        || (inputs.length && OTP_TEXT.test((document.body && document.body.innerText || '').slice(0, 5000)))) reasons.push('two_factor');
    return reasons;
  };
  let timer = null;
  const rescan = () => {
    clearTimeout(timer);
    timer = setTimeout(() => {
      const reasons = F.scan();
      const key = reasons.join(',') + '|' + location.href;
      if (key === F.lastScan) return;
      F.lastScan = key;
      emit({ kind: 'intervention', reasons, url: location.href, title: document.title });
    }, 300);
  };
  F.rescan = rescan;
  const start = () => {
    rescan();
    try { new MutationObserver(rescan).observe(document.documentElement, { subtree: true, childList: true, attributes: true, attributeFilter: ['style', 'class', 'hidden', 'type'] }); } catch (_) {}
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
})();
"#;

/// Accessibility-like snapshot with refs (`e1`, `e2`...) the agent passes back as `locator`.
/// A new snapshot replaces every ref (T3: "Navigation, dialogs, and new snapshots replace refs").
pub const SNAPSHOT_SCRIPT: &str = r#"
(() => {
  document.querySelectorAll('[data-fondation-ref]').forEach(e => e.removeAttribute('data-fondation-ref'));
  let n = 0;
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    const s = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none';
  };
  const roleOf = (el) => {
    const r = el.getAttribute('role');
    if (r) return r;
    const t = el.tagName.toLowerCase();
    if (t === 'a' && el.hasAttribute('href')) return 'link';
    if (t === 'button' || (t === 'input' && ['button','submit','reset'].includes(el.type))) return 'button';
    if (t === 'input' && el.type === 'checkbox') return 'checkbox';
    if (t === 'input' && el.type === 'radio') return 'radio';
    if (t === 'input' || t === 'textarea') return 'textbox';
    if (t === 'select') return 'combobox';
    if (/^h[1-6]$/.test(t)) return 'heading';
    if (t === 'img') return 'img';
    if (t === 'iframe') return 'iframe';
    if (t === 'form') return 'form';
    if (t === 'dialog') return 'dialog';
    return null;
  };
  const nameOf = (el) => {
    const aria = el.getAttribute('aria-label');
    if (aria) return aria.trim();
    if (el.id) { const l = document.querySelector('label[for="' + CSS.escape(el.id) + '"]'); if (l) return l.innerText.trim(); }
    const wrap = el.closest('label'); if (wrap && wrap !== el) return wrap.innerText.trim();
    if (el.placeholder) return el.placeholder;
    if (el.alt) return el.alt;
    if (el.title) return el.title;
    if (el.tagName === 'INPUT' && ['button','submit','reset'].includes(el.type)) return el.value || '';
    if (el.tagName === 'IFRAME') return el.src || '';
    return (el.innerText || el.textContent || '').trim().replace(/\s+/g, ' ').slice(0, 120);
  };
  const walk = (el) => {
    const out = [];
    for (const c of el.children) {
      if (!visible(c) && c.tagName !== 'OPTION') continue;
      const role = roleOf(c);
      const kids = walk(c);
      if (role) {
        const ref = 'e' + (++n);
        c.setAttribute('data-fondation-ref', ref);
        const node = { ref, role, name: nameOf(c) };
        if ('value' in c && c.tagName !== 'BUTTON' && role !== 'button' && role !== 'link') {
          node.value = c.type === 'password' ? (c.value ? '••••' : '') : String(c.value ?? '');
        }
        if (c.type === 'checkbox' || c.type === 'radio') node.checked = !!c.checked;
        if (c.disabled) node.disabled = true;
        if (/^H[1-6]$/.test(c.tagName)) node.level = Number(c.tagName[1]);
        if (c.tagName === 'SELECT') node.options = Array.from(c.options).map(o => o.value);
        if (kids.length && !['button','link','heading','textbox'].includes(role)) node.children = kids;
        out.push(node);
      } else {
        out.push(...kids);
      }
    }
    return out;
  };
  const tree = { role: 'document', name: document.title, children: document.body ? walk(document.body) : [] };
  return { tree, visibleText: (document.body ? document.body.innerText : '').slice(0, 20000), url: location.href, title: document.title };
})()
"#;

/// Resolves a locator to a point in the viewport after scrolling the element into view.
/// `locator`: a snapshot ref (`e12`), `text=...`, or a CSS selector. Errors start with `stale:` or
/// `missing:` so the caller can return T3's messages.
pub fn locate_script(locator: &str) -> String {
    let lit = serde_json::to_string(locator).unwrap_or_else(|_| "\"\"".into());
    format!(
        r#"(() => {{
  const loc = {lit};
  let el = null;
  if (/^e\d+$/.test(loc)) {{
    el = document.querySelector('[data-fondation-ref="' + loc + '"]');
    if (!el) return {{ error: 'stale:' + loc }};
  }} else if (loc.startsWith('text=')) {{
    const want = loc.slice(5).trim();
    const all = Array.from(document.querySelectorAll('button,a,label,input[type=submit],input[type=button],[role],h1,h2,h3,p,span,div,li,td'));
    el = all.find(e => (e.innerText || e.value || '').trim() === want) || all.find(e => (e.innerText || e.value || '').includes(want));
  }} else {{
    try {{ el = document.querySelector(loc); }} catch (e) {{ return {{ error: 'invalid:' + e.message }}; }}
  }}
  if (!el) return {{ error: 'missing:' + loc }};
  el.scrollIntoView({{ block: 'center', inline: 'center', behavior: 'instant' }});
  const r = el.getBoundingClientRect();
  const editable = el.isContentEditable || ['INPUT','TEXTAREA','SELECT'].includes(el.tagName);
  return {{ x: r.left + r.width / 2, y: r.top + r.height / 2, width: r.width, height: r.height, editable, tag: el.tagName }};
}})()"#
    )
}

/// Runs `body` with `el` bound to the located element (`return` a JSON value).
pub fn with_element_script(locator: &str, body: &str) -> String {
    let lit = serde_json::to_string(locator).unwrap_or_else(|_| "\"\"".into());
    format!(
        r#"(() => {{
  const loc = {lit};
  let el = null;
  if (/^e\d+$/.test(loc)) el = document.querySelector('[data-fondation-ref="' + loc + '"]');
  else if (loc.startsWith('text=')) {{ const w = loc.slice(5).trim(); el = Array.from(document.querySelectorAll('*')).find(e => (e.innerText||'').trim() === w); }}
  else {{ try {{ el = document.querySelector(loc); }} catch (_) {{}} }}
  if (!el) return {{ error: (/^e\d+$/.test(loc) ? 'stale:' : 'missing:') + loc }};
  {body}
}})()"#
    )
}
