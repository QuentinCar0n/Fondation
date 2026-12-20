# Multi-account Claude and Codex (design)

Date: 2026-12-18. Status: design approved by the maintainer; this spec needs his review before the plan.

## 1. Goal

Run Fondation with several Claude accounts and several Codex (ChatGPT) accounts at the same time, for two reasons:

- **Separation.** Personal, work and client work use different accounts (billing, confidentiality).
- **Continuity.** When one account reaches its usage limit, a thread can go on with another account.

Adding an account must take one short flow. An account must never break another one. Credentials are never shared between accounts.

## 2. Decisions (from the maintainer)

| Topic | Decision |
|---|---|
| Purpose | Both separation and continuity |
| Shared by default | Instructions and memory, MCP servers, skills, agents, commands, settings and hooks. Each item can be unshared per account |
| Limit reached | A setting chooses: offer another account, switch automatically, or wait |
| Account of a thread | Chosen for each new thread in the composer (no per-project default) |
| Providers | Claude first, Codex in the same model |

Known risk, told to the maintainer: using several subscriptions to get past usage limits can go against the provider's terms. Fondation cannot guarantee that an account is never suspended. It avoids patterns that look like abuse (section 7).

## 3. Approach

**One account is one provider instance with its own configuration folder.**

- Claude reads `CLAUDE_CONFIG_DIR`. Codex reads `CODEX_HOME`. Fondation already starts a Claude instance with its own `CLAUDE_CONFIG_DIR` (`crates/fondation-providers/src/claude.rs`, `registry.rs`). It also reads Codex profiles from `~/.fondation/codex-accounts.json` for usage limits (`crates/fondation-remote/src/usage_limits.rs`).
- Several accounts can run at the same time. Each process has its own folder, so no session or credential leaks between accounts.
- The composer model picker already selects a provider instance.

Rejected approaches:

- **Swapping credentials in one folder** (the approach of "swap" tools). Only one account can be active. Running threads compete for the same file, and a swap breaks turns that are in flight.
- **One macOS user per account.** Full isolation, but each account needs its own password, Keychain and paths. Too heavy for this need.

## 4. Data model

New daemon store table `accounts`:

| Field | Meaning |
|---|---|
| `id` | `acc_<ulid>` |
| `provider` | `claude` or `codex` |
| `label`, `color` | Shown in the picker, on the thread and in Settings |
| `config_dir` | `<data_dir>/accounts/<id>/` (absolute path) |
| `shared` | List of shared items, default all (section 5) |
| `instance_id` | The provider instance created for this account |
| `created_at`, `last_used_at` | For the default selection and for sorting |

The main account is the user's existing folder (`~/.claude`, `~/.codex`). It appears in the list as "Main" and cannot be deleted. Its folder is never moved or rewritten.

Each account owns one provider instance. The instance config carries `CLAUDE_CONFIG_DIR=<config_dir>` (Claude) or `CODEX_HOME=<config_dir>` (Codex). The Codex adapter gets the same `config_dir` support as the Claude adapter. The Codex profiles file stays readable; accounts created in Fondation are also written there, so usage limits list them.

Each thread already records its `provider_instance_id`. Each turn records the instance that ran it, so the thread log shows which account did each turn.

## 5. Sharing

Shared items are symbolic links from the account folder to the main folder. Credentials are never linked.

| Item | Claude (in `~/.claude`) | Codex (in `~/.codex`) |
|---|---|---|
| Instructions | `CLAUDE.md` | `AGENTS.md` |
| Memory and transcripts | `projects/` | `sessions/`, `archived_sessions/` |
| MCP servers | the MCP sections of `settings.json`, see below | `config.toml` MCP sections, see below |
| Skills, agents, commands, plugins | `skills/`, `agents/`, `commands/`, `plugins/` | `prompts/` |
| Settings and hooks | `settings.json`, `hooks/` | `config.toml` |

Never shared: `.credentials.json`, the Keychain entry, `auth.json`, MCP OAuth tokens, caches and logs.

Rules:

- A shared item that the main folder lacks is created there as an empty folder or file, then linked.
- Unsharing an item replaces the link with a copy of the current content. The copy then belongs to the account. Sharing it again shows a confirmation: "Replace this account's copy with the shared one?".
- `settings.json` and `config.toml` hold both MCP servers and other settings. When "Settings and hooks" is shared, the whole file is linked and MCP servers follow. When only "MCP servers" is shared, Fondation writes the account's own settings file and copies the MCP sections from the main file on every change it sees (file watch). The copy is one-way, main to account.
- Sharing `projects/` (Claude) or `sessions/` (Codex) is what lets a thread resume on another account with its history (section 6).
- A health check runs at daemon start and when Settings opens: broken links are recreated, and a real file found where a link should be is kept and reported (never deleted).

## 6. Flows

### Add an account

Settings > Accounts > "Add account":

1. Choose the provider (Claude or Codex) and a name. A color is picked automatically and can be changed.
2. Fondation creates the folder, the links and the provider instance.
3. "Sign in" runs the provider's login with the account's folder (`claude /login` with `CLAUDE_CONFIG_DIR`, `codex login` with `CODEX_HOME`). The login opens in the browser. On the iPhone, the step shows "Sign in on your Mac".
4. The row shows: signed in or not, plan if the provider reports it, current usage from the usage-limit readers.

Delete asks for confirmation. It removes the instance and the folder. Links are removed; the main folder is never touched. Threads keep their history and show the account as "Deleted account".

### Choose the account of a new thread

The composer model picker groups models by account (account name and color as section headers). A new thread starts with the last account used, and the user changes it before sending. A running thread shows its account in the thread header.

### Limit reached

The provider reports a usage limit; the thread is already shown as "Limited" (`runState.isPausedLimit`). Settings > Accounts > "When an account reaches its limit":

- **Offer another account** (default): the thread shows "Continue with <account>" for each account of the same provider that has quota left. A tap resumes the thread on that account.
- **Switch automatically**: the thread resumes on the next account of the same provider with quota left, ordered by least recently limited. A line in the thread says "Continued with <account> (Main reached its limit)".
- **Wait**: nothing changes; the thread resumes when the limit resets.

Resuming on another account changes the thread's `provider_instance_id` and starts the next turn with the shared history. When the history folder is not shared for one of the two accounts, the resume starts a new provider session with a summary of the thread (the existing compaction path), and the line says so.

## 7. Safety

- At most one automatic switch per thread per hour. After that, the thread falls back to "Offer another account".
- No loop: an account that reported a limit is skipped until its reset time, when the provider gives one, or for one hour.
- Never two accounts on the same provider session at once.
- Credentials stay in each account's folder or Keychain entry. Fondation never reads or copies them.
- The account folder is mode 0700.

## 8. API

- `GET /api/accounts`: list with sign-in state and usage.
- `POST /api/accounts` `{ provider, label, color?, shared? }`: create.
- `PATCH /api/accounts/{id}` `{ label?, color?, shared? }`: rename, recolor, change sharing.
- `DELETE /api/accounts/{id}`: delete (refused for Main).
- `POST /api/accounts/{id}/login`: run the provider login.
- `POST /api/threads/{id}/continue-with` `{ account_id }`: resume a limited thread on another account.
- Server setting `account_limit_action`: `offer` (default), `switch`, `wait`.

All writes need the API token (SEC1).

## 9. Apps

- **Mac.** Settings > Accounts page (list, add, sign in, sharing switches, limit setting). Composer picker grouped by account. Thread header shows the account. "Continue with" buttons on a limited thread.
- **iPhone and iPad.** Same picker, header and buttons. The account list is read only, except rename and recolor. Adding an account and signing in happen on the Mac.

## 10. Tests

- Store: account create, update, delete; Main cannot be deleted.
- Sharing: links created, unshare makes a copy, reshare replaces after confirmation, health check repairs broken links and keeps real files.
- MCP-only sharing copies the MCP sections and nothing else.
- Instance: the Claude process gets `CLAUDE_CONFIG_DIR`, the Codex process gets `CODEX_HOME`.
- Limit: offer, switch and wait; one automatic switch per hour; a limited account is skipped until reset.
- Continue-with: the thread's instance changes and the next turn runs on the new account.
- E2E bench: two accounts of the test provider; a scripted limit on the first; the thread continues on the second.

## 11. Out of scope

- Other providers (OpenCode, Gemini, ACP agents).
- Sharing between two different Macs.
- Choosing an account automatically by project (the maintainer chose per thread).
