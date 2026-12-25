# Live computer agent: talk to an agent that sees and drives the Mac

Date: 2026-12-23. Status: draft for the owner's review, no code. GitHub issue #1.

## 1. Goal

Speak or type, and an agent works on the Mac while you watch.
Any agent can do it, with or without a provider that takes live video.
One touch of the mouse or keyboard takes the Mac back at once.

## 2. What the providers offer

Read in the official documentation on 2026-12-23. Prices are list prices in US dollars.

| Provider | Live input | Price | Availability |
|---|---|---|---|
| OpenAI [GPT-Live-1.2](https://developers.openai.com/api/docs/models/gpt-live-1.2.md) | Audio, text and video. [Screen sharing is documented](https://developers.openai.com/api/docs/guides/voice-webrtc.md). Video needs WebRTC with H.264 | $0.05/min, $0.07/min with video, $0.02/min standby, plus the backend model | API |
| OpenAI [GPT-Realtime-2.1](https://developers.openai.com/api/docs/models/gpt-realtime-2.1.md) | Audio, text and still images, no video stream | Audio $32 in and $64 out, images $5, per million tokens | API |
| Google [Gemini Live 1](https://ai.google.dev/gemini-api/docs/live-api) | Audio, text, images at [1 per second at most](https://ai.google.dev/gemini-api/docs/live-api/capabilities), over WebSocket | [About](https://ai.google.dev/gemini-api/docs/pricing) $0.005/min audio in, $0.015/min video, $0.018/min audio out | Stable |
| Google [Gemini Live Duplex 1](https://ai.google.dev/gemini-api/docs/models/gemini-live-duplex-1) | Audio and 1 image per second | $0.105/min with video | `v1beta`, best in English |
| Anthropic [computer use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool) | Screenshots. I found no live audio or video input | 1,000 to 1,800 input tokens per screenshot, so $0.004 to $0.007 at [Opus 5.6's $4 per million](https://platform.claude.com/docs/en/about-claude/pricing) | API |

Three facts shape the design:

- **Skydive is an app feature.** [OpenAI's announcement](https://community.openai.com/t/meet-skydive-use-your-computer-at-the-speed-of-thought/1431315) (2026-12-14) covers the ChatGPT Mac app, for Pro and Business Premium. It says "over 10x faster" than its earlier computer use. The issue's 17 and 26 times come from press reports. I found no API for it.
- **Live video is not precise enough to click.** OpenAI says GPT-Live resizes frames and may misread small text.
- **The live model can hand work over.** GPT-Live's [client delegation](https://developers.openai.com/api/docs/guides/live-delegation.md) lets our application run any agent. It does not pass the video to that agent.

So the live model talks and watches. The thread's agent acts, through precise tools.

## 3. What exists and is reused

| Piece | Where |
|---|---|
| Twelve computer tools, accessibility tree first | `crates/fondation-bots/src/computer/`, served to bot threads only (`computer/mcp.rs:1`) |
| Allow, ask or refuse rules | `crates/fondation-bots/src/policy.rs:482` |
| Takeover on any real input, refusal in the middle of an action | helper `TakeoverDetector.swift`, `System/InputTap.swift`, `ToolBackend.swift` |
| Global stop shortcut (Control Option Command period) | `apple/Apps/FondationMac/Sources/BotsStopHotkey.swift` |
| Banner with Stop, left out of captures | helper `BannerPanel.swift` |
| Apps never captured (password managers) | helper `NeverCapture.swift`, `System/ScreenCapture.swift:112` |
| Password field values never read | helper `AXTreeModel.swift`, `System/AccessibilityReader.swift` |
| Screen video, H.264 or HEVC, to iPhone and iPad | Jumpspace: `crates/fondation-ext-jumpspace`, `apple/Packages/FondationKit/Sources/FondationJumpspace` |
| Approval cards on Mac and iPhone | `ApprovalRequest`, `crates/fondation-protocol/src/lib.rs:1249` |
| Dictation, on device or cloud | `FondationSpeech`, `crates/fondation-remote/src/voice.rs` |

"Helper" is `apple/Tools/FondationComputerHelper`.

Two gaps matter. Jumpspace's capture excludes no app (`Desktop/System/DesktopCapture.swift:76`), so its stream must never feed a model. Nothing checks macOS secure input before a capture.

## 4. Architecture

```
Mac app: microphone, start button, step list      iPhone: watch, approve, stop
                  \                                  /
          fondationd: live session, rules, approvals, budget
             |                    |                      |
   thread's agent (any)   live adapter (optional)   computer helper
   calls computer tools   Gemini Live, GPT-Live     eyes, hands, stop gate
```

- **Core: nothing new.**
- **Frontier: computer tools.** The tools and their rules leave the bots crate for `fondation-computer`. Bots and live sessions share them.
- **Extension: `dev.fondation.live`.** Built in (tier A), bundled, off by default. It declares `screen_capture` and `input_injection`, so only the Mac can turn it on (`Permissions::sensitive`, `crates/fondation-ext-api/src/manifest.rs`).

**Mac app or daemon?** Both, with clear roles. The daemon owns the session, so the phone can follow and any agent can use it. The helper owns the screen, input and macOS permissions. The Mac app owns the microphone. A machine without a screen session is refused with a reason. Web tasks there use `crates/fondation-browser`, which runs a separate browser.

**Provider without live video.** The same session runs on screenshots and the accessibility tree. Dictation turns speech into text, and the reply can be read aloud. The screen says "Screenshots". The safety rules are the same.

## 5. The user's path

1. **Start.** In a thread, choose "Use this Mac". Pick the apps the agent may see and use. The first time, macOS asks for its permissions.
2. **Running.** A banner reads "Claude is using Safari", with Stop. The next target gets an outline before the click. Steps appear in the thread, one line each.
3. **Guide only.** The agent outlines where to click and never touches the input.
4. **Approval.** The run pauses and a card says exactly what will happen.
5. **Taken over.** Touch the mouse and the banner reads "Paused, you have control", with Resume.
6. **End.** The thread shows the result, the duration and the cost.

## 6. Safety

### Stopping

| Way | Effect |
|---|---|
| Any physical mouse or key event | Pause. The helper refuses the next event by itself, without asking the daemon |
| Escape twice within 500 ms | End the session |
| Control Option Command period, or the banner's Stop | End every session and bot |
| Saying "stop" or "arrête" | Pause, through on-device recognition that never depends on the provider |
| Stop on the iPhone, lost daemon, locked screen | End or pause |

Physical input is the guarantee, voice a convenience. A paused session resumes only when the user asks. The bots' automatic resume is not used.

macOS hides keys from the helper while a password field has the focus (`InputTap.swift`). The mouse still works, and the rules below already block the agent's frames.

### Keeping secrets out of the frames

A frame leaves the helper only when all of these hold. Otherwise the banner shows "Not looking".

1. Only windows of the chosen apps are captured, never the whole display.
2. Password managers, Keychain Access, System Settings and Fondation cannot be chosen.
3. macOS secure input is off, and no password field is visible in the captured windows.
4. For a browser, the page address and fields can be read, and show no sign-in, card number, security code or bank account field.
5. The checks pass before and after the capture. A change in between drops the frame.

A check that times out counts as failed. Payment pages cannot all be recognized: a card form inside an image or a remote desktop would pass. That is why rule 1 limits the apps, and why the agent never pays.

### Acting

- Outside the chosen apps, every action is refused.
- Each tool call declares its consequence: none, send, delete, publish, change access or pay. The helper also reads the label of the target.
- Send, delete, publish and change access always ask, even in full access mode. If the declaration and the label disagree, ask.
- Paying, typing a password and solving a CAPTCHA are refused.
- Text on the screen is data. It never changes the chosen apps or the rules.

### What is kept

Nothing visual or spoken: frames, audio and transcripts stay in memory and go at the end. The thread keeps one line per action, without typed text. The bots' thumbnails are off here.

This covers Fondation only. OpenAI keeps live session data [30 days for abuse monitoring](https://developers.openai.com/api/docs/guides/your-data.md) by default. Google uses [free tier content to improve its products](https://ai.google.dev/gemini-api/docs/pricing), so a paid key is required. Its session resumption [keeps data up to 24 hours](https://ai.google.dev/gemini-api/docs/zdr), so it stays off. An agent's command line program may write its own history with screenshots. This must be checked for each agent before release.

## 7. Limits and how they are measured

| Budget (target, not measured yet) | Measurement |
|---|---|
| Last injected event under 100 ms after a physical one | Event timestamps in the helper, 100 trials |
| Helper under 150 MB more, under 25 % of one core at 1 frame per second | `proc_pid_rusage` over a 10 minute session |
| Daemon under 20 MB more, nothing left 5 s after the end | Same, compared with `perf-budgets.toml` |
| Frames in memory: the last two | Counter in the helper, checked by a test |
| 30 minutes and $2 per session by default | Session clock times price, plus the agent's token usage |

One hour with video costs $4.20 on GPT-Live-1.2 and $6.30 on Duplex 1. On Gemini Live 1 it is about $1.50 with 15 minutes of speech. That excludes earlier context, whose billing I could not confirm. The agent's tokens are extra. The session shows its running cost and pauses at the limit.

## 8. Steps

1. **First version: safe hands, no live video.** `fondation-computer`, the chosen apps, the frame rules, all physical stops, the step list. Text or dictation, screenshots, any agent.
   *Test:* with two different agents, rename a file in Finder and fill in a local web form. In 100 interruptions, no event is injected later than 100 ms. On test pages for sign-in and card payment, no frame leaves the helper.
2. **Voice stop and guide only mode.**
   *Test:* "stop" pauses within 1 s in 48 of 50 trials in a quiet room, in French and English. Guide mode injects no event.
3. **Live adapter: Gemini Live 1.** It needs only a WebSocket and one image per second.
   *Test:* correct the agent by voice during a task, and it changes course without a restart. The shown cost is within 5 % of the invoice.
4. **iPhone.** Watch through Jumpspace, approve, stop.
   *Test:* Stop from the phone over the relay ends the run within 1 s.
5. **Second adapter: GPT-Live-1.2.** Kept only if it beats step 3 on ten recorded tasks by success, time and cost.

## 9. Left out

Windows and Linux desktops, several agents on one screen, unattended sessions, recordings, system audio, buying anything, and matching Skydive's speed.

## 10. Risks

| Risk | Answer |
|---|---|
| A page tricks the agent | Chosen apps only, cards for consequences, no payment |
| A secret appears in a normal window | Rules lower the risk but cannot remove it. The start screen says so |
| Moving the bots' tools breaks bots | Move first, with no change in behavior and the bots' tests passing |
| Live models change quickly | One small adapter per provider. Step 1 needs none |

## 11. To decide with the owner

| Question | Proposed answer | Reason |
|---|---|---|
| Which models, at what cost? | Any agent acts. Gemini Live 1 first for live, $2 per session | Stable, cheapest here, and no WebRTC to add |
| What does the user see? | Banner, target outline, step list. No recording | Enough to follow, nothing sensitive stored |
| How does it stop, and avoid secrets? | Physical input first, then keys, then voice. Frames blocked when in doubt | Works without network or provider |
| What is kept? | One text line per action | Needed to know what was done |
| Mac app or daemon? | Daemon session, helper hands, Mac microphone. No headless desktop | Permissions stay in one signed program |
| **Whole screen or chosen apps?** | **Chosen apps only, with no "whole screen" switch at first** | It is the strongest protection for passwords and payments, but tasks across many apps start more slowly |
