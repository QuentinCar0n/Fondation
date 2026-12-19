Fixes #212 — prepared overnight by Fondation's **Nightly issue fixer** automation.

### Cause
The ring read cached limits before the tunnel reconnected.

### What changed
- `Sources/UsageStore.swift` — wait for connected

```mermaid
flowchart LR
  n0["Relay tunnel"]
  n1["UsageStore<br/><small>waits for connected</small>"]
  n2["/api/usage/limits"]
  n3["Usage ring"]
  n0 --> n1 --> n2 --> n3
  style n1 fill:#fdf2f8,stroke:#db2777
```

### Verification
- Tests: `swift test` — 312 passed, 0 failed
- Risk: low — reconnect path only
- Diff: 2 files, +38 −11
- Tries: 1 · duration 12 min · cost $1.42

📄 Full PDF report (cause, diagram, diff, before/after screenshots): Fondation › Automations › Reports

> Draft pull request opened by an automation. Review before merging; Fondation never merges.
