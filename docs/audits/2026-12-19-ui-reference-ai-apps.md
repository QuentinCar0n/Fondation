# UI reference: best AI apps and iOS 26 Liquid Glass, applied to Fondation (2026-12-19)

Goal set by the maintainer: Fondation on iPhone (then Mac) should match the polish, restraint and complexity level of the best AI chat apps and of Apple's own iOS 26 apps. This document describes patterns only. No brand, logo, name or asset is to be copied.

Read-only research. No code changed. Companion to [`2026-12-19-design-premium.md`](2026-12-19-design-premium.md) (coherence, tokens, palette). This one is about chrome: composer, buttons, bars, transparency, message list, home, motion.

## 0. Evidence and its limits

- **Apple guidance** was read in full (HIG Materials, Buttons, Toolbars, Color; Adopting Liquid Glass; Applying Liquid Glass to custom views). These are the hard rules below.
- **AI apps**: the web tools return text, not images, so App Store screenshots could not be viewed directly. The AI-app patterns come from official help pages and changelogs, press descriptions and user reports (all listed in section 11), cross-checked against each other. Where a value is a recommendation rather than an observation, it says so.
- **Fondation**: renders in [`design/e2e/2026-12-19-contrast/shots/`](../../design/e2e/2026-12-19-contrast/shots/) and [`design/e2e/2026-12-18-final-proof/shots/`](../../design/e2e/2026-12-18-final-proof/shots/), measured at 3x (1206 px = 402 pt), plus the SwiftUI source.

## 1. What the reference apps converge on

| Pattern | Observed in | Source |
|---|---|---|
| Composer = one rounded box at the bottom: text on top, one row of controls under it: `+`, model picker, mic, then send | Claude iOS redesign (plus, model picker, mic beside the box); ChatGPT new mobile experience (model name next to `+` in the expanded box) | [S10], [S11], [S12] |
| Extra composer options folded into `+` (files, camera, photos, styles, projects) | Claude (prompt-bar options condensed into a plus button); ChatGPT web (tools menu next to `+`) | [S13], [S14] |
| Model picker is a small control; long press gives a second level (effort) | Claude redesign | [S11] |
| Dictation turns the composer into a recording state; `+` becomes `X` (cancel) | ChatGPT iOS | [S15] |
| Users want to review dictated text before it sends | ChatGPT community complaints | [S16], [S17] |
| User message in a bubble, assistant reply as plain text with no bubble | Claude iOS refresh (caption: "blue question bubble, sans reply, new message box and icon tab bar") | [S10] |
| Chat list behind a two-line menu glyph top left (sidebar or full page), new chat top right | ChatGPT (menu icon opens sidebar with recent chats and search) | [S12] |
| Few bottom tabs, the composer is the focal point; tab bar built to give the input field prominence | Claude redesign (custom tab bar "to give the message input field more visual prominence") | [S11] |
| Bottom bars that collapse on scroll down and return on scroll up | Arc Search; iOS 26 `tabBarMinimizeBehavior` | [S18], [S3] |
| Fast, snappy motion is a large part of perceived quality | Arc Search review | [S18] |
| Glass only on the floating chrome, variable blur at scroll edges, solid outlines under Increase Contrast | Linear iOS 26 teardown | [S19] |
| Glass capsule composer, controls step back while focused | Slack iOS 26 | [S20] |

The common thread: **one floating input, four controls, everything else one tap deeper.** None of these apps shows permission, device, compaction or context controls in the resting composer.

## 2. Composer spec

### Layout (iPhone)
Two tiers inside one glass shape. Values are recommendations aligned with HIG metrics and with what Fondation already draws.

| Part | Value |
|---|---|
| Side margins | 12 pt from screen edges (Fondation already: 12 pt) |
| Gap above home indicator / keyboard | 8 pt |
| Shape | `RoundedRectangle(cornerRadius: 26, style: .continuous)`. Controls are 44 pt at a 4 pt inset, so their 22 pt radius is concentric with 26 |
| Material | `glassEffect(.regular, in: shape)`, not interactive (the box itself is not a button). No stroke, no shadow, no fill on top of it |
| Text tier | Body 17 pt, line height about 22 pt, 14 pt horizontal padding, 12 pt top padding, grows to 6 lines then scrolls |
| Placeholder | 2 to 3 words, tertiary label: "Ask anything" or "Reply". No syntax hints in the placeholder |
| Control row | 44 pt high: `[+] [model ⌄] .......... [mic] [send]` |
| Resting height | about 96 pt with one line of text (44 row + 52 text tier) |

Optional collapsed variant (ChatGPT style): a single 52 pt capsule `[+] Ask anything [mic] [send]` that expands to the two-tier box on focus, showing the model chip. Only worth it if the thread needs the extra 44 pt of vertical space.

### The only four visible controls
1. **`+`** (leading). Symbol `plus`, 19 pt medium, primary label color, 44 pt circle hit area, no own background (it sits on the composer's glass). Opens a menu or sheet.
2. **Model chip**. Text only, callout 15 pt medium, primary label, trailing `chevron.down` 11 pt semibold secondary. Shows the short display name (no provider logo, no status shield). Tap: model list. Long press: effort, Fast mode, account.
3. **Mic** (trailing, before send). `mic` 18 pt regular, secondary label, 44 pt hit area, no background.
4. **Send / Stop** (trailing). 36 pt disc inside a 44 pt hit area. States in the table below.

### Where everything else goes
| Item now in Fondation's composer row | New home |
|---|---|
| Permission mode (shield) | `+` menu, section "Access" with a checkmark list. The current mode shows as a one-line note above the composer only when it is not the default (for example "Full access") |
| Devices and browser tabs count ("2") | Thread header subtitle or the thread `...` menu ("Devices and tabs") |
| Compaction control (B1, advanced) | `+` menu, advanced section, or `/compact` command |
| Provider logo / account badge in the model chip | Long press on the model chip |
| Attach files, camera, photos, @ files, / commands, $ skills, instructions | `+` menu, in that order. `@`, `/` and `$` keep working as typed triggers |
| Follow-up mode (queue or steer) | Long press on Send while a turn runs (already a menu) |
| Read aloud bar, quote, fresh session banner | Above the composer, outside the glass, as one row at most |

### Send and Stop states
| State | Visual | Haptic |
|---|---|---|
| Empty draft, idle | Disc filled with label color at 8 % (neutral glass), arrow `arrow.up` 16 pt semibold in tertiary. Disabled | none |
| Draft ready | Disc filled with the accent, arrow in `onAccent`. Transition 0.18 s cross-fade plus 0.9 to 1.0 scale | none |
| Sending | Same disc, arrow replaced by a 14 pt spinner for at most the round trip | `send` on tap |
| Turn running, empty draft | Disc filled with label color, `stop.fill` 13 pt in background color | `stop` on tap |
| Turn running, draft present | Accent disc with `arrow.up`; long press offers Queue or Steer | `send` |

Only one tinted control in the composer at a time (HIG Color: "Refrain from adding color to the background of multiple controls" [S6]).

### Dictation state
The control row morphs in place (glass morph with `glassEffectID`, [S7]):
`[X cancel] [waveform, full width] [stop: keeps text] [send: stops then sends]`.
- Cancel and stop are 36 pt neutral discs, send is the accent disc.
- Waveform uses the accent at live mic level, nothing else animates.
- On stop the text lands in the field and stays editable (users ask for this [S16], [S17]). Send from dictation is the explicit fast path.
- Haptic `start` when recording begins, `stop` when it ends.

### Mac
Same anatomy, platform sizes: 13 pt body, 28 pt controls, radius 16, `glassEffect` on macOS 26 (regular material before), Return sends, Shift-Return new line. Model chip and `+` on the left, mic and send on the right.

## 3. Round icon button spec (Liquid Glass)

| Property | Value |
|---|---|
| Hit target | 44 x 44 pt minimum (HIG Buttons [S4]) |
| Visual size | 44 pt circle in bars; 36 pt disc when nested in the composer (4 pt inset) |
| Symbol | SF Symbol, no circled variants (HIG Toolbars: borders are unnecessary because the glass is the container [S5]). 17 pt regular in bars, `.imageScale(.medium)`. Weight follows adjacent text |
| Material | System toolbar glass when the button is a `ToolbarItem` (do nothing custom). Custom floating button: `.buttonStyle(.glass)`; primary: `.buttonStyle(.glassProminent)` [S3] |
| Tint | Monochrome label color by default. Only the single primary action per view gets a tinted (accent) background, and the color goes on the background, not the symbol [S6] |
| Grouping | Related actions share one glass capsule; unrelated ones are split with `ToolbarSpacer(.fixed)`. At most three groups per bar, primary action alone on the trailing side [S3], [S5] |
| Pressed state | Free with `.glass` (scale and highlight). Custom: scale 0.97, 0.12 s ease-out, never a color change only [S4] |
| Floating | Buttons float on the glass layer; content scrolls under them with the scroll edge effect. No extra shadow under system glass |
| Accessibility | Every icon has an accessibility label. Increase Contrast and Reduce Transparency handled by system styles |

## 4. Navigation chrome

**Thread screen (top bar)**
- Leading: system back (round glass chevron).
- Center: title, 17 pt semibold, one line, centered; optional subtitle 13 pt secondary (project). Use `navigationTitle` plus `navigationSubtitle` (iOS 26) instead of a custom principal view.
- Trailing: one glass group `[...]` (thread menu), then a fixed spacer, then `[square.and.pencil]` new chat. Both 44 pt circles.
- No bottom bar on the thread: the composer is the bottom bar.

**Chats list**
- Reached from the home by the two-line menu glyph top left (already so), and by edge swipe.
- Large title "Chats" leading. Trailing: at most two groups: `[search]` alone or inside `[... more]`, and `[new chat]` separate.
- Search: tap the magnifier to reveal a search field, or a search tab role on the tab bar (`Tab(role: .search)`) if the tab bar stays [S3].

**Home**
- Leading: menu glyph (chats). Trailing: account bubble. Center: optional project menu ("notes-app ⌄") as the title, replacing the chip above the composer.

**Bottom bars**
- If tabs stay (Chats, Pull requests, Usage), use the system `TabView` tab bar with `tabBarMinimizeBehavior(.onScrollDown)` on list screens [S3]. Hide it on thread and home (composer owns the bottom).
- Never stack a tab bar, a pill and a composer at the same time.

## 5. Transparency rules

1. **Glass is for the control layer only**: bars, toolbar buttons, the composer, the tab bar, one floating pill. Never on cards, bubbles, rows or banners in the content (HIG Materials: "Don't use Liquid Glass in the content layer" [S1]).
2. **Regular glass everywhere**. Clear glass only over photos or video, with a 35 % dark dim if the media is bright [S1].
3. **Never glass on glass.** A pill over the composer, a card over the composer, a chip inside a glass bar: pick one surface.
4. **Scroll edges are the system's job.** Top: `scrollEdgeEffectStyle(.soft, for: .top)` with no custom toolbar background. Bottom: put the composer in `safeAreaBar(edge: .bottom)` so the system applies the edge effect under it [S3]. Do not add painted gradients or material veils on top of the system effect.
5. **Solid where reading matters**: transcript canvas, code blocks, approval cards, settings groups, full-height sheets. Use `systemBackground` or the raised fill, no blur.
6. **Color through glass, not on it.** Glass stays monochrome; tint only the one primary action [S6].
7. **Accessibility settings win.** Reduce Transparency and Increase Contrast must make every custom surface opaque with a hairline (system styles do this; custom ones must be tested) [S3].
8. **Limit concurrent glass views** and group custom ones in one `GlassEffectContainer` [S7].

## 6. Message list

| Element | Rule |
|---|---|
| User message | Trailing bubble, max width about 80 % (56 pt leading spacer), radius 20 continuous, 14 x 10 pt padding, raised neutral fill (no accent), body 17 pt |
| Assistant message | Plain text on the canvas, full column width, 16 pt margins, body 17 pt, line height about 24 pt, paragraph spacing 12 pt |
| Between turns | 24 pt; within a turn 12 pt |
| Actions row | Only under the latest finished reply (others on long press). Order: copy, read aloud, branch, share. One gray (secondary at 60 %), 15 pt symbols, 36 pt hit areas with 4 pt gaps, no timestamp text (timestamp in the long-press menu or on tap) |
| Code block | Solid raised fill, radius 12, 12 pt padding, mono 14 pt, horizontal scroll by default, header row with language (caption) and a copy button (32 pt) |
| Inline code | Mono at body -2 pt, raised fill with 4 pt radius and 2 pt horizontal padding. Long paths wrap at `/` or truncate in the middle; never a full-width gray slab |
| Tool calls | One collapsed line per group: `Ran 3 commands >` in secondary 15 pt, chevron rotates on expand. Expanded rows: monospace command, status glyph only on failure |
| Streaming indicator | Before the first token: a single "Thinking" label in secondary with a slow shimmer (one loop per screen). During tokens: text appears with a 0.12 s fade per chunk; no caret, no spinner next to it |
| Approval or question | One inline card in the content (solid), no repeated pill at the bottom (see premium audit P0-3) |

## 7. Empty state and home

- One centered group at the optical center (about 40 % from the top): optional small mark (32 pt), then one greeting line, display 28 pt. Nothing loops.
- Suggestions: up to 3 short chips (callout 15 pt, capsule, neutral raised fill) directly above the composer, only for a new user or an empty project. They disappear on typing.
- Connection status: shown only when it is not "connected" (as a single line under the greeting). When all is well, silence.
- One "Continue" affordance at most (a thread that needs you), as a solid row above the composer or as a badge on the menu glyph, not as a glass card.
- Density target: greeting + composer + at most one more element on the resting screen.

## 8. Typography and spacing

Use the scale already set in the premium audit (section 4): Display 28/34 semibold, Title 20/25, Headline 17/22 semibold, Body 17/24, Callout 15/20, Footnote 13/18, Caption 11/13. Mono = body -2 pt. All through Dynamic Type.

Spacing on a 4 pt grid: 4, 8, 12, 16, 20, 24, 32, 48. Screen margin 16 (transcript) and 12 (composer). Bar buttons 44 pt. Composer radius 26, bubble 20, card 19, code 12, inline code 4.

## 9. Motion and haptics

| Moment | Motion | Haptic |
|---|---|---|
| Keyboard up | Composer rides the keyboard through the safe area, no custom animation. Home hero shrinks with the keyboard curve | none |
| Send | User bubble appears at the bottom with a 0.28 s critically damped spring (slide up 8 pt plus fade), list scrolls to end with the same spring; send disc returns to neutral | `send` (light impact) on tap |
| First token | "Thinking" label cross-fades into text (0.18 s) | none |
| Streaming | Chunk fade 0.12 s, auto-scroll only if the user is at the bottom; a "new messages" pill otherwise | none |
| Turn done | Actions row fades in (0.18 s) | `turnDone` (soft) only if the app is foreground and the user did not scroll away |
| Stop | Stop disc morphs back to send (glass morph) | `stop` (rigid) |
| Dictation | Row morphs to the recording row with `glassEffectID` | `start` / `stop` |
| Tab bar | Minimizes on scroll down, expands on scroll up (system) | `select` on tab change |

Reduce Motion: every spring becomes a 0.18 s fade; nothing scales.

## 10. Fondation today vs the reference

Observed on [`ios-G3-home-light.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G3-home-light.png), [`ios-G2-dark.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G2-dark.png), [`ios-G3-chats-dark.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G3-chats-dark.png), [`ios-A5-first-thread.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-A5-first-thread.png), [`ios-G1-AX5.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-G1-AX5.png).

What is already right: two-tier glass composer with 26 pt concentric radius and 44 pt controls; 44 pt round glass buttons on the home; user bubble vs plain assistant text; collapsed "Ran 1 command >" rows; dictation row in the Claude style; system tab bar on Chats; semantic haptics.

What to change, by priority:

| # | Change | Where (file:line) | Why |
|---|---|---|---|
| 1 | Composer row down to four controls: remove the permission chip, the devices/tabs count and the B1 compaction control from the row; move them to the `+` menu, the thread menu and long press on the model chip | `MobileShell.swift:1186` (permission chip), `:1190-1192` (preview controls), `:1193` (B1 control), `:1194-1197` (iPad duplicates); `MobileAttachmentTray.swift` (new "Access" and advanced sections) | Today 6 controls on iPhone (`+`, shield, model, "2", mic, send); the reference has 4. At AX5 the send button is clipped off screen ([`ios-G1-AX5.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-G1-AX5.png)) |
| 2 | Placeholder to "Ask anything" / "Reply" | `MobileShell.swift:2176` | "Ask anything. @ files, / commands" is a tutorial in the input; triggers stay discoverable in the `+` menu |
| 3 | Model chip: display name only, no provider logo, no auto capitalization ("Replay v1 (Local)"); effort and Fast on long press | `MobileComposerViews.swift:588-640` (`MobileComposerModelChip`), `:207-218` (capitalizing), `MobileShell.swift:1277-1290` | Restraint; one name on both platforms (premium audit C5) |
| 4 | Composer bottom edge: replace the painted `MobileEdgeFrost` (ultra-thin material plus 45 % canvas veil) with `safeAreaBar(edge: .bottom)` and the system soft scroll edge | `MobileChatUI.swift:24-61` (stack and `scrollEdge`), `:65-83` (`MobileEdgeFrost`) | HIG asks custom bars to register for the system scroll edge effect; the custom veil plus glass composer is glass over material |
| 5 | Thread top bar: drop the custom 94 % canvas gradient toolbar background, keep only `.scrollEdgeEffectStyle(.soft, for: .top)`; title via `navigationTitle` + `navigationSubtitle`, centered | `MobileChatUI.swift:89-108` (`MobileHeaderScrimBar`), `MobileNativeRoot.swift:561-571`, `:897-912` | Custom bar backgrounds interfere with Liquid Glass and the edge effect [S3], [S5] |
| 6 | New chat button on the thread renders as a 56 pt wide capsule next to 44 pt circles: give it the same circle as back and `...` | `MobileNativeRoot.swift:613-621` (`MobileBarTextGlyph` at `:650-660`) | Measured 56 x 44 pt vs 44 x 44 pt on [`ios-G2-dark.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G2-dark.png). Keep the text item workaround for the Duo layout but fix its width |
| 7 | Chats header: split the four-icon capsule (search, bell, more, new chat) into `[search] [bell ...]` and a separate `[new chat]` with `MobileToolbarGap`; remove the "Archived 1" chip (it is in More) and fold the "Bots / + New bot" row into More or a single row only when bots exist | `MobileChatsList.swift:772-806`, `:1066-1069`; `MobileBotsStrip.swift:16-121` | HIG: group by function, primary action separate, max three groups [S3], [S5]. Four accents of chrome before the first chat |
| 8 | Home: one centered group. Drop the wordmark plus glow plus breathing loop, keep the greeting; show the connection pill only when not connected; move the project chip into the title menu; Continue card solid, not glass | `MobileShell.swift:737-770` (phone home layout), `MobileScreensBrandMark.swift:104-170` (`MobileNewChatHero`, breathe at `:151`, glow at `:164`), `MobileHomeContinueCard.swift:44` (`fondationGlass`), `MobileHome.swift:46-59` (toolbar) | Today: wordmark, greeting, status pill, glow, Continue card, project chip, composer = 7 elements; reference: 2 or 3. Glass card stacked above the glass composer breaks "no glass on glass" |
| 9 | Message actions: one gray for all icons, 15 pt symbols in 36 pt targets, order copy, read aloud, branch, share; timestamp out of the row | `SharedViews.swift:1150-1173` (`AssistantMessageActions`); share uses `.tertiary` at `:1155`, branch uses `primary.opacity(0.35)` at `:1160` | Two different grays visible on [`ios-A5-first-thread.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-A5-first-thread.png); 13 pt in 32 pt is below the comfortable target |
| 10 | Inline code: rounded 4 pt background and smart wrapping for long paths | `MarkdownView.swift:463-468` | Long paths render as a full-width gray slab with square corners ([`ios-A5-first-thread.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-A5-first-thread.png)) |
| 11 | One signal per state: hide the bottom "Needs your OK" pill while the approval card is visible | `MobileTurnActivityLive.swift:65`, `MobileThreadStatusLine.swift` | Same as premium audit P0-3; it sits between the content and the composer |
| 12 | Send disc states: neutral disc when empty, accent when ready, label-filled stop while running; verify the stop disc matches | `MobileShell.swift:1064-1084` (`sendButton`), `MobileThreadComposerControls.swift:152-225` (`MobileComposerActionButton`, disc at `:218-223`) | Already close; align colors with section 2 and use `onAccent` on the accent disc |
| 13 | Tab bar: `tabBarMinimizeBehavior(.onScrollDown)` on Chats, PRs, Usage; one symbol family (`bubble.left.and.bubble.right` vs home bar `bubble.left` today) | `MobileNativeRoot.swift:189-206`, `MobileHome.swift:217-226` | Two different Chats glyphs between the system bar and the custom home bar; minimize gives the content room [S3] |
| 14 | Composer body text through Dynamic Type role (Body), not a fixed 17 / 14 pt | `MobileComposerParts.swift:79` | AX5 clipping and type scale (premium audit P1-2) |

Mac follow-up (same rules, smaller): composer row to `+`, model, mic, send; title bar groups per section 3; glass only on the composer and toolbar groups.

## 11. Sources

Apple (rules):
- [S1] HIG, Materials (Liquid Glass, regular vs clear, content layer, 35 % dim): https://developer.apple.com/design/human-interface-guidelines/materials
- [S2] Liquid Glass technology overview: https://developer.apple.com/documentation/technologyoverviews/liquid-glass
- [S3] Adopting Liquid Glass (custom backgrounds, scroll edge effect, `safeAreaBar`, `.glass` / `.glassProminent`, `ToolbarSpacer`, `tabBarMinimizeBehavior`, search tab, concentric shapes): https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass
- [S4] HIG, Buttons (44 x 44 pt, press state, one or two prominent buttons): https://developer.apple.com/design/human-interface-guidelines/buttons
- [S5] HIG, Toolbars (grouping, symbols without borders, prominent trailing action, three groups max, title under 15 characters): https://developer.apple.com/design/human-interface-guidelines/toolbars
- [S6] HIG, Color, "Liquid Glass color" (tint sparingly, color on background of the primary action only): https://developer.apple.com/design/human-interface-guidelines/color
- [S7] Applying Liquid Glass to custom views (`glassEffect`, `GlassEffectContainer`, `glassEffectID`, morphing): https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views
- [S8] Apple newsroom, new software design (June 2025): https://www.apple.com/newsroom/2025/06/apple-introduces-a-delightful-and-elegant-new-software-design/

AI apps and teardowns (patterns):
- [S10] Claude for iOS design refresh, changelog and screenshot caption: https://claude.com/changelog/claude-for-ios-design-refresh
- [S11] Claude mobile app tab bar redesign (input field prominence, long press on tabs): https://designcompass.org/en/2026/11/23/claude-mobile-app-tab-bar-redesign/ and composer description (plus, model picker, mic; long press for effort): https://ithinkdiff.com/claude-mobile-app-redesign-tab-bar-code-sessions
- [S12] OpenAI help, new ChatGPT mobile experience (model name next to `+`, sidebar via menu icon, tab bar): https://help.openai.com/articles/20001723
- [S13] TestingCatalog, Claude composer options condensed into a plus button: https://www.testingcatalog.com/development-underway-for-custom-styles-in-claude-mobile-apps
- [S14] BGR, ChatGPT composer tools menu next to `+`: https://bgr.com/tech/chatgpt-got-a-makeover-but-all-of-your-ai-tools-are-still-there
- [S15] ChatGPT iOS turns `+` into `X` during dictation: https://digg.com/ai/vh2qstw3
- [S16] OpenAI community, hold-to-record usability: https://community.openai.com/t/drag-and-hold-to-record-breaks-usability-on-ios/1273423
- [S17] OpenAI community, dictation should show text before sending: https://community.openai.com/t/voice-dictation-no-longer-shows-transcribed-text-before-sending-major-usability-regression/1177339
- [S18] MacStories, Arc Search review (collapsed bottom bar, motion): https://www.macstories.net/reviews/arc-search-for-iphone/ and App Store listing (bar collapses on scroll): https://apps.apple.com/us/app/arc-search-modern-ai-browser/id6472513080
- [S19] Linear, building their Liquid Glass (layers, variable edge blur, contrast outlines): https://linear.app/now/linear-liquid-glass
- [S20] Slack for iOS 26 (glass capsule composer, controls that step back): https://slack.com/blog/news/redesigning-slack-ios26
- [S21] Perplexity iOS redesign (swipe left for library, right for Discover, refined model selector): https://www.thetechoutlook.com/news/apps/perplexity-ios-update-brings-new-navigation-voice-enhancements-and-improved-search
