// Guest page (T3 GuestPage.tsx). Every value from the server goes through textContent:
// nothing the thread or the owner writes can run as markup here.
(function () {
  "use strict";
  var base = location.pathname.replace(/\/+$/, "");
  var api = base + "/api";
  var app = document.getElementById("app");
  var MAX_FILES = 4, MAX_BYTES = 8 * 1024 * 1024, MAX_TEXT = 4000, MAX_NAME = 40;
  var state = { rev: null, data: null, staged: [], sending: false, error: null, offline: false, draft: "", ended: false };

  function el(tag, attrs, children) {
    var n = document.createElement(tag);
    if (attrs) for (var k in attrs) {
      var v = attrs[k];
      if (v === null || v === undefined || v === false) continue;
      if (k === "text") n.textContent = v;
      else if (k === "class") n.className = v;
      else if (k.slice(0, 2) === "on") n.addEventListener(k.slice(2), v);
      else n.setAttribute(k, v === true ? "" : v);
    }
    (children || []).forEach(function (c) { if (c) n.appendChild(typeof c === "string" ? document.createTextNode(c) : c); });
    return n;
  }
  function svg(path) {
    var ns = "http://www.w3.org/2000/svg";
    var s = document.createElementNS(ns, "svg");
    s.setAttribute("viewBox", "0 0 24 24"); s.setAttribute("fill", "none"); s.setAttribute("stroke", "currentColor");
    s.setAttribute("stroke-width", "2"); s.setAttribute("stroke-linecap", "round"); s.setAttribute("stroke-linejoin", "round");
    s.setAttribute("aria-hidden", "true");
    var p = document.createElementNS(ns, "path"); p.setAttribute("d", path); s.appendChild(p);
    return s;
  }
  var PAPERCLIP = "M21.44 11.05l-9.19 9.19a6 6 0 0 1-8.49-8.49l9.19-9.19a4 4 0 0 1 5.66 5.66l-9.2 9.19a2 2 0 0 1-2.83-2.83l8.49-8.48";
  var ARROW_UP = "M12 19V5M5 12l7-7 7 7";
  var X = "M18 6 6 18M6 6l12 12";

  function show(node) { app.replaceChildren(node); }
  function notice(title, detail) {
    show(el("div", { class: "notice", role: detail ? "alert" : null }, [
      el("p", { class: "notice-title", text: title }),
      detail ? el("p", { class: "notice-detail", text: detail }) : null,
    ]));
  }
  function invalid() { notice("This link has ended or is not valid", "Ask the owner for a new link. Each link works in one browser."); }
  function ended() { state.ended = true; notice("This link has ended", "The owner stopped sharing this thread."); }

  function request(method, path, body) {
    var opts = { method: method, credentials: "same-origin", cache: "no-store", headers: {} };
    if (body !== undefined) { opts.headers["Content-Type"] = "application/json"; opts.body = JSON.stringify(body); }
    return fetch(api + path, opts).then(function (r) {
      return r.text().then(function (t) {
        var j = null; try { j = t ? JSON.parse(t) : null; } catch (e) { j = null; }
        return { status: r.status, body: j };
      });
    });
  }

  // T3 formatGuestExpiry.
  function expiry(ms) {
    var left = ms - Date.now();
    if (left <= 0) return "Expired";
    var minutes = Math.max(1, Math.floor(left / 60000));
    return minutes >= 60 ? Math.floor(minutes / 60) + "h left" : minutes + "m left";
  }

  // Code fences and inline code; the rest stays plain text.
  function prose(text) {
    var wrap = el("div", { class: "assistant", dir: "auto" });
    String(text || "").split(/```/).forEach(function (part, i) {
      if (i % 2 === 1) {
        var body = part.replace(/^[^\n]*\n/, "");
        wrap.appendChild(el("pre", null, [el("code", { text: body.replace(/\n$/, "") })]));
        return;
      }
      part.split(/`([^`\n]+)`/).forEach(function (seg, j) {
        wrap.appendChild(j % 2 === 1 ? el("code", { text: seg }) : document.createTextNode(seg));
      });
    });
    return wrap;
  }

  function fileUrl(id) { return api + "/file/" + encodeURIComponent(id); }
  var IMAGE = { "image/png": 1, "image/jpeg": 1, "image/gif": 1, "image/webp": 1 };
  function attachments(list, served) {
    if (!list || !list.length) return null;
    return el("div", { class: "files", "aria-label": "Attached files" }, list.map(function (a) {
      if (!served) return el("span", { class: "chip", text: a.name });
      if (IMAGE[a.mime]) {
        return el("a", { href: fileUrl(a.id), target: "_blank", rel: "noopener noreferrer" }, [
          el("img", { src: fileUrl(a.id), alt: a.name, loading: "lazy" }),
        ]);
      }
      return el("a", { class: "chip", href: fileUrl(a.id), rel: "noopener noreferrer", download: a.name, text: a.name });
    }));
  }

  var STATUS = { pending: "Waiting for approval", sent: "Sent", dismissed: "Not sent" };

  function item(it, guestName) {
    switch (it.type) {
      case "user_message": {
        var mine = it.guest && it.guest === guestName;
        return el("div", { class: "row user" }, [
          it.guest ? el("span", { class: "who", text: mine ? "You" : it.guest + " (guest)" }) : null,
          attachments(it.attachments, true),
          it.text ? el("div", { class: "bubble" + (it.guest ? " guest" : ""), dir: "auto", text: it.text }) : null,
        ]);
      }
      case "assistant_message": return el("div", { class: "row" }, [prose(it.text)]);
      case "reasoning":
        return el("details", { class: "reasoning" }, [el("summary", { text: "Reasoning" }), el("p", { text: it.text })]);
      case "command":
        return el("div", { class: "work" }, [
          el("span", { class: "code", text: "$ " + it.command }),
          it.exit_code !== null && it.exit_code !== undefined && it.exit_code !== 0 ? el("span", { text: "exit " + it.exit_code }) : null,
        ]);
      case "file_change":
        return el("div", { class: "work" }, [
          el("span", { class: "code", text: it.path }),
          el("span", { class: "add", text: "+" + it.added }),
          el("span", { class: "del", text: "-" + it.removed }),
        ]);
      case "plan":
        return el("div", { class: "plan" }, [el("h2", { text: it.title || "Plan" }), el("p", { text: it.text })]);
      case "todo":
        return el("ul", { class: "todo" }, (it.items || []).map(function (t) {
          return el("li", { class: t.status === "completed" ? "done" : null, text: t.text });
        }));
      case "activity": return el("div", { class: "work", text: it.text });
      default: return null;
    }
  }

  function readFile(f) {
    return new Promise(function (resolve, reject) {
      var r = new FileReader();
      r.onload = function () { resolve(String(r.result).replace(/^data:[^,]*,/, "")); };
      r.onerror = function () { reject(r.error); };
      r.readAsDataURL(f);
    });
  }

  function addFiles(list) {
    state.error = null;
    for (var i = 0; i < list.length; i++) {
      if (state.staged.length >= MAX_FILES) { state.error = "Attach up to 4 files."; break; }
      state.staged.push(list[i]);
    }
    var total = state.staged.reduce(function (n, f) { return n + f.size; }, 0);
    if (total > MAX_BYTES) { state.error = "Files can total up to 8 MB."; }
    render();
  }

  function send(textarea) {
    var text = textarea.value.trim();
    if (state.sending || (!text && !state.staged.length) || !state.data) return;
    var total = state.staged.reduce(function (n, f) { return n + f.size; }, 0);
    if (total > MAX_BYTES) { state.error = "Files can total up to 8 MB."; render(); return; }
    state.sending = true; state.error = null; render();
    Promise.all(state.staged.map(function (f) {
      return readFile(f).then(function (data) { return { name: f.name, mime: f.type || "application/octet-stream", data: data }; });
    })).then(function (files) {
      return request("POST", "/messages", { shareId: state.data.view.shareId, text: text, files: files });
    }).then(function (r) {
      state.sending = false;
      if (r.status === 200) { state.staged = []; state.draft = ""; poll(true); }
      else if (r.status === 410) { ended(); return; }
      else state.error = (r.body && r.body.message) || "Something went wrong. Try again.";
      render();
      var t = document.querySelector("textarea"); if (t) t.focus();
    }).catch(function () { state.sending = false; state.error = "Could not reach the server."; render(); });
  }

  function composer() {
    var d = state.data;
    var textarea = el("textarea", {
      "aria-label": "Message", placeholder: "Message", rows: "2", dir: "auto", maxlength: String(MAX_TEXT),
      oninput: function (e) { state.draft = e.target.value; sendBtn.disabled = state.sending || (!e.target.value.trim() && !state.staged.length); },
      onkeydown: function (e) { if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); send(textarea); } },
      onpaste: function (e) {
        var files = e.clipboardData && e.clipboardData.files;
        if (files && files.length) { e.preventDefault(); addFiles(files); }
      },
    });
    textarea.value = state.draft;
    var input = el("input", { type: "file", multiple: true, hidden: true, "aria-label": "Files to attach",
      onchange: function (e) { addFiles(e.target.files || []); e.target.value = ""; } });
    var sendBtn = el("button", { type: "submit", class: "icon send", "aria-label": "Send" }, [svg(ARROW_UP)]);
    sendBtn.disabled = state.sending || (!state.draft.trim() && !state.staged.length);
    var staged = state.staged.length ? el("ul", { class: "staged", "aria-label": "Attached files" }, state.staged.map(function (f, i) {
      return el("li", null, [
        el("span", { text: f.name }),
        el("button", { type: "button", class: "icon", "aria-label": "Remove " + f.name,
          onclick: function () { state.staged.splice(i, 1); state.error = null; render(); } }, [svg(X)]),
      ]);
    })) : null;
    var form = el("form", { class: "composer",
      onsubmit: function (e) { e.preventDefault(); send(textarea); },
      ondragover: function (e) { if (e.dataTransfer && Array.prototype.indexOf.call(e.dataTransfer.types, "Files") >= 0) e.preventDefault(); },
      ondrop: function (e) { if (e.dataTransfer && e.dataTransfer.files.length) { e.preventDefault(); addFiles(e.dataTransfer.files); } },
    }, [
      staged, textarea,
      el("div", { class: "controls" }, [
        input,
        el("button", { type: "button", class: "icon", "aria-label": "Attach files", onclick: function () { input.click(); } }, [svg(PAPERCLIP)]),
        d.view.model && d.view.model.name ? el("span", { class: "model", "aria-label": "Model: " + d.view.model.name, text: d.view.model.name }) : null,
        state.error ? el("p", { class: "error approve", role: "alert", text: state.error }) : el("p", { class: "approve", text: "The owner approves each message" }),
        sendBtn,
      ]),
    ]);
    return el("div", { class: "dock" }, [el("div", { class: "lane" }, [
      form,
      state.offline ? el("p", { class: "offline", text: "The owner's computer is offline." }) : null,
    ])]);
  }

  var stickToEnd = true;
  function render() {
    var d = state.data;
    if (!d || state.ended) return;
    var hadFocus = document.activeElement && document.activeElement.tagName === "TEXTAREA";
    var nearEnd = (window.innerHeight + window.scrollY) >= document.body.scrollHeight - 80;
    document.title = d.view.title || "Shared thread";
    var rows = d.items.map(function (it) { return item(it, d.view.guestName); });
    // A guest message the owner has not sent yet, or chose not to send (sent ones are in the thread).
    d.view.messages.filter(function (m) { return m.status !== "sent"; }).forEach(function (m) {
      rows.push(el("div", { class: "row user" }, [
        el("span", { class: "who", text: "You" }),
        attachments(m.attachments, m.status !== "dismissed"),
        m.text ? el("div", { class: "bubble " + (m.status === "dismissed" ? "dismissed" : "waiting"), dir: "auto", text: m.text }) : null,
        el("span", { class: "status", text: STATUS[m.status] || m.status }),
      ]));
    });
    if (d.running) rows.push(el("div", { class: "typing", text: "Working..." }));
    app.replaceChildren(
      el("header", { class: "bar" }, [
        el("h1", { text: d.view.title || "Shared thread" }),
        el("span", { class: "expiry", id: "expiry", text: expiry(d.view.expiresAtMs) }),
      ]),
      el("main", { class: "lane timeline" }, rows),
      composer()
    );
    if (hadFocus) { var t = document.querySelector("textarea"); if (t) { t.focus(); t.setSelectionRange(t.value.length, t.value.length); } }
    if (stickToEnd && (nearEnd || state.rev === null)) window.scrollTo(0, document.body.scrollHeight);
  }

  setInterval(function () {
    var e = document.getElementById("expiry");
    if (e && state.data) e.textContent = expiry(state.data.view.expiresAtMs);
  }, 30000);

  var polling = false;
  function poll(now) {
    if (polling && !now) return;
    polling = true;
    var q = state.rev !== null && !now ? "?rev=" + state.rev : "";
    request("GET", "/view" + q).then(function (r) {
      polling = false;
      if (r.status === 200 && r.body) {
        state.offline = false;
        var changed = r.body.rev !== state.rev;
        state.data = r.body; state.rev = r.body.rev;
        if (changed) render();
        return setTimeout(poll, 50);
      }
      if (r.status === 410) return ended();
      if (r.status === 403) return invalid();
      if (r.status === 401) return join();
      state.offline = r.status === 503;
      if (state.data) render(); else notice(state.offline ? "The owner's computer is offline." : "Could not reach the server.");
      setTimeout(poll, 3000);
    }).catch(function () {
      polling = false;
      state.offline = true;
      if (state.data) render(); else notice("Could not reach the server.");
      setTimeout(poll, 3000);
    });
  }

  function join() {
    var input = el("input", { id: "guest-name", class: "field", autocomplete: "name", dir: "auto", maxlength: String(MAX_NAME) });
    var button = el("button", { type: "submit", class: "primary", text: "Join", disabled: true });
    var error = el("p", { class: "error", role: "alert" });
    input.addEventListener("input", function () { button.disabled = !input.value.trim(); });
    var form = el("form", { class: "join", onsubmit: function (e) {
      e.preventDefault();
      var name = input.value.trim();
      if (!name || button.disabled) return;
      button.disabled = true;
      request("POST", "/redeem", { name: name }).then(function (r) {
        if (r.status === 200) return poll(true);
        if (r.status === 410) return ended();
        if (r.status === 403) return invalid();
        error.textContent = (r.body && r.body.message) || "Something went wrong. Try again.";
        button.disabled = false;
      }).catch(function () { error.textContent = "Could not reach the server."; button.disabled = false; });
    } }, [
      el("h1", { text: "Join a shared thread" }),
      el("label", { for: "guest-name" }, ["Your name", input]),
      error, button,
      el("p", { class: "hint", text: "The owner sees your name and approves each message before the agent gets it." }),
    ]);
    show(form);
    input.focus();
  }

  request("GET", "/session").then(function (r) {
    if (r.status === 200) return poll(true);
    if (r.status === 401) return join();
    if (r.status === 410) return ended();
    if (r.status === 503) return notice("The owner's computer is offline.", "The page reconnects when it is back.") || setTimeout(function () { location.reload(); }, 5000);
    invalid();
  }).catch(function () { notice("Could not reach the server."); });
})();
