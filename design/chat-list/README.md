# Chat list: projects and standalone chats

Two variants were rendered with `render-variants.swift` (`swift -module-cache-path $TMPDIR/mc design/chat-list/render-variants.swift design/chat-list`):

- `variant-a-sections.png`: one scroll. Pinned (only when pins exist), Chats (threads without a project, 5 latest, "Show all"), then Projects: one compact row per project (icon, name, chat count, attention dot, last activity, "+", fold chevron) with its 3 latest chats inline and "Show all N".
- `variant-b-segmented.png`: a Chats | Projects segment; all chats by date, projects as cards on the second segment.

Picked: **A**. It keeps both levels visible at once, answers "where are my loose chats" at the top, and a project costs one 48 pt row when folded. B hides projects behind a tap and repeats project chats in the Chats tab.

Row rules (both platforms):

- Title on one line (Settings > Thread rows > Title > Wrap to two lines brings back a second line only when the title does not fit).
- One secondary line: status text when it matters (Working 3m, Needs approval, error), relative time, project name only in flat lists (Pinned, search, shelves).
- Status as a small mark in the leading column: spinner (working), amber dot (needs you), red dot (failed), muted check (unread finished turn).
- Provider mark 14 pt at the trailing edge of the title line. No project icon inside a project group.

Implemented captures (throwaway daemon, replay provider): `implemented-top.png`, `implemented-projects.png`, `implemented-collapsed.png`.

Model: `ThreadListOrder.organize` in FondationKit (standalone = the hidden "No project" project or an unknown project id). The iOS list (`MobileChatsOrganized.swift`) and the Mac "group by project" sidebar both use it.
