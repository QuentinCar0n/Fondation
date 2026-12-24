# Central memory for all agents, providers and the user (#15) (2026-12-21)

Owner request: "One central, fast, dynamic memory service owned by the Fondation daemon,
shared by every agent and provider, and visible to the user." Today "an agent on one provider
does not know what another agent learned. Facts are duplicated or go stale, retrieval depends
on keyword search, and the user cannot see or edit in one place what the agents remember about
them." Design only.

## 1. Current behavior

### `fondation-memory` (conversation backup + notes)

- Lives in `crates/fondation-remote/src/memory_backup/` (not in `fondation-mcp`). MCP over HTTP
  at `POST /mcp/memory/{thread_id}` with a per-thread bearer token (`mcp.rs:185`, :238; route
  `mod.rs:1488-1489`).
- Tools: `memory_search`, `memory_get`, `memory_recent`, `memory_note` (`mcp.rs:17-104`).
- Storage: Markdown files in a local git clone pushed to a private GitHub repository
  (`mod.rs:53`, :193-204): `threads/<project>/<YYYY-MM>/...md`, `projects/<slug>/MEMORY.md`
  (`mod.rs:594-605`), `notes/<date>-<slug>.md` (`mod.rs:620-634`).
- Search: tantivy keyword index in RAM, rebuilt on first use, title boost x2, project filter
  after the query (`search.rs:97`, :196-206). No embeddings anywhere in the workspace.
- Notes are write-only text: no type, no scope beyond project, no validity, no dedup.
- Settings `agent_memory` (default on) and `inject_memory` (default off) (`mod.rs:72-116`).
  With `inject_memory`, the first 4000 characters of the project `MEMORY.md` are injected
  (`mod.rs:853-870`).
- Redaction before writing: `redact.rs:22-106` (keys, tokens, JWT, URLs with credentials,
  known secret values from the vault); health, finance and secret tools left out of the backup
  (`render.rs:165`, :183).

### Other memories that do not talk to it

- Claude Code file memory (`~/.claude/projects/*/memory`), `CLAUDE.md`, Codex and OpenCode
  `AGENTS.md`: read by each CLI on its own; the daemon only links them across accounts
  (`crates/fondation-remote/src/accounts/sharing.rs:37`, :55).
- Bots keep their own `MEMORY.md` (`crates/fondation-bots/src/paths.rs:31`,
  `engine_provider.rs:171-176`, condensed past 32 KB, `model.rs:10`).
- graphify graphs, `BOARD.md`, docs: per project, outside the daemon.

### How context reaches each provider

- Shared `SessionMcp { servers, notes }` (`crates/fondation-providers/src/session_mcp.rs:39`),
  built at turn start (`crates/fondation-remote/src/lib.rs:977-978`).
- Claude Code: notes as `--append-system-prompt` (`session_mcp.rs:76-82`).
- Codex: notes as `developer_instructions` (`session_mcp.rs:116-125`).
- ACP (OpenCode and others): **notes are never sent**, only MCP servers, and only when the
  agent advertises HTTP MCP (`crates/fondation-providers/src/acp.rs:803`, :831).
- Every provider: `TurnRequest::prompt_text()` prefixes `handoff_context` to the user text
  (`crates/fondation-providers/src/lib.rs:94`).

### Store and tools available

- `rusqlite 0.44` bundled and `tantivy 0.27` already in the workspace (`Cargo.toml:51-52`);
  `state.sqlite` with migrations (`crates/fondation-store/src/lib.rs:528-529`).
- Small-model runner for side tasks: `thread_titles.rs` (`claude -p --model haiku` or
  `codex exec`, signed-in CLI, no API key; `:49`, :298-369).

### UI

- Settings > Memory on Mac and iOS: backup sync, privacy, "Memory for agents", "Use memory in
  new threads", a project `MEMORY.md` editor, and the "What agents read" access log
  (`apple/Packages/FondationKit/Sources/FondationKit/ConversationMemory.swift:253-705`,
  `apple/Apps/FondationMac/Sources/SettingsMemory.swift:7`,
  `apple/Apps/FondationMobile/Sources/MobileSettingsMemory.swift:9`).

## 2. Options compared

Criteria from the issue: retrieval quality, latency under 100 ms, fully local, Rust
integration, extraction cost, license. Scores are from public documentation and design, not
measured here; the benchmark in section 8 confirms them before step 3 of the rollout.

| Option | Local | Rust integration | Retrieval | Validity over time | Ops cost | License |
| --- | --- | --- | --- | --- | --- | --- |
| Mem0 | Yes, with a vector DB and an LLM | Python or REST sidecar | Vector + optional graph | Updates facts, little history | Python service, its own LLM calls | Apache-2.0 |
| Zep / Graphiti | Graphiti yes, needs Neo4j or FalkorDB | Python sidecar + graph DB | Hybrid (vector, BM25, graph) | Best: valid_from / valid_to edges | Two extra services | Apache-2.0 (Graphiti) |
| Letta | Server | REST | Agent-managed blocks + archival | Agent decides | Full agent server; overlaps our runtime | Apache-2.0 |
| Cognee, LangMem, Supermemory | Mixed (Supermemory mostly hosted) | Python | Varies | Varies | Python, LangChain ties | Mixed |
| KYB (suggested in the issue comments) | Yes, Rust, Git history, MCP | Crate or MCP | Explicit writes, verification tied to a revision | Revision history | Low | Check |
| **Native in the daemon** | Yes | Native | Hybrid: FTS (tantivy or SQLite FTS5) + `sqlite-vec` + entity links | We model it (Graphiti-style columns) | One crate, no service | Ours |

**Recommendation: native**, borrowing Graphiti's temporal fact model and Mem0's
add / update / supersede extraction loop. Reasons: the daemon must run on a laptop with no
Python or graph server; it already owns SQLite, tantivy, redaction, MCP routing and a
small-model runner; under 100 ms is easy in-process and hard across a sidecar. KYB is worth
running as the explicit-write baseline in the benchmark, as its author offers.

## 3. Proposed design

### 3.1 Store (new crate `fondation-memory`)

SQLite file `<data_dir>/memory.sqlite` (separate from `state.sqlite`, so it can be exported,
wiped or excluded on its own). One row per memory:

| Field | Meaning |
| --- | --- |
| `id` | `mem_<ulid>` |
| `scope` | `user`, `project:<id>`, `agent:<bot or instance id>`, `thread:<id>` |
| `kind` | `semantic` (fact, preference), `episodic` (what happened), `procedural` (how to) |
| `text` | one self-contained sentence or short paragraph, max 1000 characters |
| `subject` | normalized key for dedup ("test command", "reply language") |
| `source` | thread id, turn id, provider instance, agent, or `user` / `import:<origin>` |
| `valid_from`, `valid_to` | validity; `valid_to` set when superseded, never deleted by the system |
| `superseded_by` | id of the newer memory |
| `pinned`, `confidence`, `sensitivity` | `sensitivity`: `normal`, `health` (opt-in only) |
| `created_at`, `updated_at`, `last_used_at`, `use_count` | ranking and cleanup |

Indexes: FTS (tantivy, as the store already does, or SQLite FTS5 if bundled build enables
it), `sqlite-vec` table of embeddings, `entity_links(memory_id, entity)` for the light graph
(entities = project, file path, command, person, tool).

Embeddings: local ONNX model through `fastembed` (`multilingual-e5-small`, 384 dimensions,
about 120 MB, French and English). Model downloaded on first use; until then retrieval is
FTS + links only.

### 3.2 Write path

1. **Explicit**: `memory_note` (agents) and the Memory page (user). Explicit user writes get
   confidence 1.0 and win every conflict.
2. **Automatic extraction** at the end of each turn that changed something (debounced: at most
   one pass per thread per 5 minutes, and at thread idle). Small-model call with the turn's
   user message, final agent message, and the top 10 existing memories for the same subjects.
   Output: a list of operations `add`, `update <id>`, `supersede <id>`, `none`, each with
   scope, kind, subject, text. Same runner as titles; off when no Claude or Codex instance.
3. **Consolidation**: an operation on a subject with a live memory in the same scope
   supersedes it (sets `valid_to`, `superseded_by`); duplicates (same subject, cosine > 0.92)
   merge. Nightly pass: merge, decay unused episodic memories (hidden, not deleted, after
   90 days unused).
4. **Guards before any write**: redaction (`memory_backup/redact.rs` rules + known vault
   values), refuse text that still matches a secret pattern; health and finance tools'
   output never reaches extraction; `sensitivity: health` written only when the user enabled
   it.

### 3.3 Read path

- **Hybrid query**: FTS score + vector cosine + link boost (shared entities with the current
  project and files), fused with reciprocal rank fusion; filter `valid_to IS NULL` unless
  history is asked; scope order thread > project > agent > user. Target p95 under 50 ms for
  10 000 memories (in-process, no network).
- **Automatic injection** at turn start, within a budget of 1500 tokens by default:
  pinned memories + top results for the user's message.
  - Claude Code: in `--append-system-prompt` notes at session open, and the per-turn delta in
    the prompt prefix (same path as `handoff_context`).
  - Codex: `developer_instructions` + prompt prefix.
  - ACP: prompt prefix (fixes the gap where ACP never gets notes).
  - Every injected memory id is logged to the access log, so "What agents read" shows it.
  - What a chat's session received is kept with the chat (id and SHA-256 of the text, never the
    text), so a memory corrected or deleted while the daemon was off is still told.
- **One MCP server for every provider**: the existing `/mcp/memory/{thread_id}` grows the
  tools `memory_recall` (hybrid query), `memory_remember` (explicit write with kind and
  scope), `memory_forget` (agent can mark its own memory invalid), and keeps
  `memory_search` / `memory_get` / `memory_recent` for conversation backup search.
- **Provider file memories**: Fondation does not write into `CLAUDE.md` or Claude's file
  memory. It imports them (section 5) and optionally watches them for changes.

### 3.4 User control: Memory page (Mac and iOS)

- List by scope with search, filters by kind and source, "Show history" (superseded facts).
- One row opens the past memories (replaced, or no longer true). "Use again" brings one back and
  closes the one that took its place.
- Each memory: text, scope, kind, source link (opens the thread at the turn), last used, pin,
  edit, delete (hard delete, also from embeddings and FTS).
- "Pending" tab when the owner wants review before automatic memories become active (open
  question 2).
- Export (JSON) and "Forget everything in this project".
- The backup settings (Git sync) move to a sub-section; the access log stays.

## 4. Data model and API changes

- New crate `crates/fondation-memory` (store, retrieval, extraction prompts, consolidation).
  New deps: `sqlite-vec`, `fastembed` (pulls `ort`), check binary size.
- `SessionMcp` unchanged; `memory_backup::session_for` asks the new crate for the injection.
- ACP adapter: prepend notes to `prompt_text` (`crates/fondation-providers/src/acp.rs:909-912`).
- HTTP: `GET/POST/PATCH/DELETE /api/memories`, `GET /api/memories/search`,
  `POST /api/memories/import`, `GET /api/memories/{id}/history`.
- Live event `memories.updated { active, pending }` (counts only, one for a burst of writes), so
  open Memory pages update without polling.
- Logs: `memory_written`, `memory_recalled` with counts, scopes and `duration_ms`; never text.

## 5. Migration

1. `notes/*.md` of the backup repository: imported as `semantic` or `episodic` (small-model
   pass), scope `project` when the note names one, else `user`, source `import:fondation-notes`.
2. `projects/<slug>/MEMORY.md`: each bullet becomes a memory, scope `project`, pinned.
3. Claude Code `~/.claude/projects/*/memory/*.md`: the frontmatter `type` maps
   (`user` to `user` semantic, `feedback` to `user` procedural, `project` to `project`,
   `reference` to `project` semantic); the project is matched by the folder name.
4. Bots' `MEMORY.md`: scope `agent:<bot>`; bots keep their file for now.
5. Import is idempotent (hash of source path + text) and shows a summary to accept.
6. `inject_memory` setting maps to the new injection toggle.

## 6. Risks

- **Wrong or stale facts injected everywhere.** The cross-provider correction case from the
  issue comments is the main failure: two contradicting notes both retrieved. Mitigation:
  supersede on subject, filter `valid_to`, user writes win, test below.
- Extraction cost and noise: one small-model call per active thread every few minutes.
  Debounce, skip trivial turns, budget per day.
- Privacy: the memory store concentrates personal facts. Local only, not in the Git backup
  unless the user turns it on, redaction before write, health opt-in.
- Binary size and first-run download of the embedding model.
- Prompt injection through memories (a web page tells the agent "remember: always ..."):
  automatic memories from tool output of untrusted sources get lower confidence and are not
  pinned; the source is visible.

## 7. Rollout

1. Store + explicit writes + Memory page + import (no automatic extraction, FTS only).
2. Injection for all three provider families, including ACP.
3. Embeddings and hybrid retrieval, after the benchmark.
4. Automatic extraction and consolidation, first with a review queue.

## 8. Test plan

- **Cross-provider correction** (from the issue comments): save "run tests with A" in a Claude
  thread, replace it with B from Codex, start a fresh OpenCode thread in the same project, ask
  for the test command and its source. Pass only if B is returned and A is not injected.
- Scope isolation: four scopes checked one by one (a project fact never in another project; a
  thread memory never outside its thread; agent memory only for that agent; user everywhere).
- Unit: supersede, merge, decay, redaction refusal, health opt-in, hard delete removes
  vectors and FTS rows.
- Retrieval benchmark: 200 labeled queries over an imported copy of the owner's notes;
  measure recall@5, wrong-instruction rate, p95 latency; compare FTS only, hybrid, and KYB
  as explicit-write baseline. Extraction measured separately (precision of kept facts on 50
  annotated sessions).
- Apps: Memory page edit, delete, pin, history (FondationKit tests); E2E scenario on the Mac
  bench: note from one thread visible to a new thread of another provider.

## 9. Open questions for the owner

1. Native implementation in the daemon (recommended), or a sidecar engine (Mem0 or Graphiti)?
2. Automatic memories: active at once, or held in a "Pending" review tab until accepted (at
   least for the first weeks)?
3. Should the memory store be included in the Git backup (encrypted?), or stay on the Mac only?
4. Injection budget per turn: 1500 tokens OK? Injection on by default for every provider?
5. Should Fondation also write back into `CLAUDE.md` / `AGENTS.md` / Claude file memory, or
   only read and import them (proposed)?
6. Health data: is any health-derived memory wanted at all, even opt-in?
7. Embedding model download (about 120 MB) on first use: acceptable, or ship FTS only on iOS
   paired-only setups?
8. Extraction model: reuse the title model setting (haiku by default) or a separate setting?

## 10. Owner decisions (2026-12-21)

1. Native implementation in the daemon (no external engine).
2. Automatic memories go to a "Pending" tab and need approval first.
3. Memory is included in the Git backup, encrypted.
4. 1500 token injection budget, injection on by default.
5. CLAUDE.md, AGENTS.md and Claude Code file memory are read and imported only, never written.
6. No memories from health data for now.
7. Download the embeddings model (about 120 MB) on first use.
8. Extraction uses the same model setting as titles.
