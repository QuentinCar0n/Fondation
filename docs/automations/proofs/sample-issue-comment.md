🌙 Fondation prepared a fix for this issue overnight: https://github.com/owner/fondation/pull/231 (draft).

**Cause:** The ring read cached limits before the tunnel reconnected.

**Tests:** `swift test` — 312 passed, 0 failed

The full report (diagram, diff, screenshots) is in Fondation › Automations › Reports. Nothing was merged.