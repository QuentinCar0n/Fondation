# Navigation flow: Home, chats, Settings (proposal, 2026-12-19)

Status: proposal, nothing implemented. Scope: iPhone first, then iPad and Mac. Nothing is removed: every destination keeps at least one path, and shortcuts (palette, widgets, deep links) stay.

Pictures: the PNGs live in `design/flow/` and stay out of git (design captures rule in `.gitignore`). Their sources are tracked: `design/flow/target-iphone.html` and `design/flow/map.html` (render with any headless Chrome at 2x). Current screens: `design/flow/current-*.png`, copied from the 2026-12-19 bench runs.

## 1. Today on iPhone

| Home | Chats list | Chats list, More menu |
|---|---|---|
| ![](../../design/flow/current-home.png) | ![](../../design/flow/current-chats.png) | ![](../../design/flow/current-chats-more.png) |

How it works in code (`apple/Apps/FondationMobile/Sources`):

- **Home** (greeting and composer) and the **Chats list** take turns in the same spot, the root of the Chats tab (`MobileNativeRoot.swift:264-279`). The "sidebar" is not a drawer: it is the Chats list itself.
- Home top left `☰` (label "Chats") swaps in the Chats list (`MobileHome.swift:47-53`). Home top right, the avatar (label "Settings") opens Settings in its own full-screen cover (`MobileHome.swift:54-62`).
- Chats list toolbar: bell (only while something waits), More `⋯`, compose `✎` (`MobileChatsList.swift:792-818`). More holds Search, Notifications, Health, Mac screen, Bots, New bot, Archived, Select chats, Settings (`MobileChatsHeader.swift:35-83`).
- Tab bar: Chats, Pull requests, Usage, shown on the list and some pushed pages, hidden on Home and threads (`MobileNativeRoot.swift:114-139, 189-212`).

![](../../design/flow/map.png)

Problems, numbered as in the map:

1. **Two different Settings.** The avatar opens one cover (`MobileHome.swift:60`), More > Settings opens another one at the root (`MobileNativeRoot.swift:86`). Same content, two doors, two behaviours.
2. **Back from a chat started on Home lands on the Chats list**, a screen the user never saw (`MobileNativeRoot.swift:47-50, 386-389`). Home feels lost after the first message.
3. **`☰` is not a menu.** It swaps the screen to the Chats list, and four other gestures do the same (Chats tab, edge swipe, Back, launch). Users expect a drawer they can close.
4. **Destinations hide in More.** Health, Bots and Archived are three taps away on iPhone, while iPad shows Bots as a tab and Mac shows Health as a sidebar row.
5. **The tab bar comes and goes.** Visible on the list, gone on Home and threads, so Pull requests and Usage seem to appear and vanish.
6. **Computers has 6 doors and 4 names** (Computers, Environments, Connections, Add environment), sheet in one place, push in another.
7. **Usage has 5 doors** (tab, Settings sheet, ring, palette, widget).
8. **Archived has 4 doors and 4 names** (Archive, Archived, Archived chats, Archived threads). Same for chat / thread elsewhere.
9. **Extensions is buried** under Settings > General and shows only when the daemon lists some.
10. **"Account" means two things**: the Settings > Account section and the Fondation Account page, both one tap from Settings home.

iPad (`Pad/PadRoot.swift`) has a cleaner sidebar-adaptable tab view (Chats, Bots, Pull requests, Usage, Settings), but the Home avatar still opens a second Settings cover. Mac already has the target shape: a sidebar with Health and Bots, Pull requests and issues in one entry, an account bar whose menu opens Settings.

## 2. How the reference apps do it

- **ChatGPT (classic layout)**: Home is a new chat. `☰` top left opens a drawer: search, a few destinations (GPTs, projects), then chat history. Your name at the bottom of the drawer opens Settings. One root, one hub, one door to Settings. The new layout adds a small bottom bar (Home, More), and early reviews complain about navigation, which argues for the classic shape. [S1], [S2]
- **Claude (late 2026 redesign)**: bottom tab bar (Chat, Projects, Code, Artifacts), the chat list is a sidebar reached from Chat, search sits at the bottom of that sidebar. The composer stays the focal point. [S3]
- **Perplexity**: Home is the ask box; swipe from the left edge for the Library (history), from the right for Discover; profile opens account and settings. [S4]

The common rule: **the new-chat screen is home, history is one gesture away, Settings hangs off your profile**, never off a "More" menu.

## 3. Two options

**Option A, drawer (recommended).** Home is the only root. `☰` or a left-edge swipe opens a real drawer: Search, New chat, then the destinations (Bots, Pull requests & issues, Health, Usage), then the chats (Pinned, Recent, Projects, Archived as the last row), and your profile row at the bottom, the one door to Settings. No tab bar on iPhone. A thread has `☰` top left, `⋯` and `✎` top right; `☰` shows the drawer with the chat selected. Same shape as the Mac sidebar and the iPad sidebar, so one mental model on all three.

**Option B, tabs.** Keep a permanent tab bar (Chats, Bots, Pull requests, Usage), the Chats tab opens on the list, `✎` opens Home as a new-chat screen pushed on top, the avatar in the list header is the one door to Settings. Closer to Claude, but Home is no longer the first screen, and the tab bar must still hide on threads, which keeps problem 5.

Why A: it fixes 1 to 5 at once, keeps Home as the first screen (the user's chosen default "Open on launch: New chat"), and matches the Mac, which users already understand.

## 4. Target map (option A)

![](../../design/flow/target-iphone.png)

| Destination | The one obvious path | Shortcuts kept |
|---|---|---|
| Home (new chat) | Launch, or `✎` top right on any screen | Drawer > New chat, palette, share sheet |
| Chats | `☰` (or edge swipe) > list | none needed |
| A chat | Drawer > row | notifications, links, palette |
| Search | Drawer > search field at the top | pull down in the drawer |
| Bots | Drawer > Bots | bot strip, What's New |
| Pull requests & issues | Drawer > Pull requests & issues (toggle on the page, done in Part 1) | PR pill on a chat row |
| Health | Drawer > Health | none |
| Usage | Drawer > Usage (shows the % badge) | ring, widget, palette |
| Archived | Drawer > Archived (last row of the list) | palette |
| Settings | Drawer > profile row | palette, `⌘,` on iPad keyboards |
| Fondation account | Settings > account card | none |
| AI accounts | Settings > AI accounts | composer model menu > Manage |
| Computers | Settings > Computers (one name everywhere) | offline pill, thread `⋯` > Computers |
| Extensions | Settings > Extensions (own row, always shown) | settings search |
| Notifications | bell in the Home and thread bars, only while something waits | drawer badge on the chat |

## 5. What moves where (nothing removed)

| Item | Today | Target |
|---|---|---|
| Chats list | screen swapped in place of Home | drawer over Home |
| Home avatar | opens Settings cover A | removed from Home; profile row in the drawer opens the one Settings |
| More menu (Chats list) | Search, Notifications, Health, Bots, New bot, Archived, Select chats, Settings | Search, Health, Bots, Archived move into the drawer; New bot goes to the Bots page `+`; Select chats becomes a long press or an Edit button in the drawer; Settings is the profile row; Notifications is the bell |
| Tab bar (iPhone) | Chats, Pull requests, Usage | gone; Pull requests & issues and Usage are drawer rows |
| Project chip above the composer | chip | title menu of Home (`notes-app ⌄`) |
| Connection pill in the list title | opens Environments sheet | shows only when offline, opens Settings > Computers |
| Computers, Environments, Connections | 4 names | "Computers" everywhere |
| Archive, Archived, Archived chats/threads | 4 names | "Archived chats" in Settings, "Archived" as the drawer row |
| Extensions | Settings > General > Extensions | Settings > Extensions, its own row |
| Settings > Account section vs account card | two "Account" | account card = Fondation account; "AI accounts", "Computers", "Usage & limits" grouped under "You" |

## 6. iPad and Mac

- **iPad**: keep the sidebar-adaptable tab view, but make its sidebar the same list as the iPhone drawer: destinations on top, chats below, profile row at the bottom (Settings stays pinned in the tab bar form). Remove the avatar's second Settings cover from Home.
- **Mac**: already in this shape. Two alignments: the Settings gear in the sidebar footer and the account bar both open the same Settings (already true), and "Machines" in the account menu becomes "Computers".

## 7. Next steps if approved

1. iPhone drawer over Home, reusing `MobileChatsList` content with a destinations block and a profile row; remove the swap in `MobileNativeRoot`.
2. One Settings presentation; delete the Home cover.
3. Renames (Computers, Archived chats, chat not thread) in one pass with the localization strings.
4. iPad sidebar content aligned; Mac "Machines" rename.
5. E2E: update G3 / G6 / G7 shots and add a scenario that walks Home > drawer > each destination > back.

## Sources

- [S1] OpenAI help, using the new experience in the ChatGPT mobile app (sidebar, profile icon opens Settings): https://help.openai.com/en/articles/20001723
- [S2] Android Authority, user complaints about the ChatGPT mobile redesign: https://androidauthority.com/chatgpt-mobile-redesign-user-complaints-3743460
- [S3] Design Compass, Claude mobile tab bar redesign: https://designcompass.org/en/2026/11/23/claude-mobile-app-tab-bar-redesign/ and iThinkDiff: https://ithinkdiff.com/claude-mobile-app-redesign-tab-bar-code-sessions
- [S4] The Tech Outlook, Perplexity iOS navigation update (left swipe Library, right swipe Discover): https://www.thetechoutlook.com/news/apps/perplexity-ios-update-brings-new-navigation-voice-enhancements-and-improved-search
- Code map of the current flow: file and line references above, read on branch `feat/bots` at `ed1a1bce`.
