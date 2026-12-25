# Artifacts and media: contract between the daemon and the apps

Date: 2026-12-23. Issues #29, #30, #31, #32. Status: the daemon side is built; the screens come next.
Direction: 1, "Cover" (`docs/design/2026-12-23-artifacts-directions.md`, `design/artifacts/index.html`).
Owner's decisions: a video plays on tap, audio keeps playing when the person leaves the chat, a
transcript is made only on request.

Code: `crates/fondation-remote/src/artifacts/`, `crates/fondation-remote/src/media_send/`,
`crates/fondation-mcp/src/visual_tools.rs`, `crates/fondation-protocol/src/artifacts.rs`,
`ArtifactTokens.swift` in FondationKit.

## 1. Artifacts

### The card

An artifact is the `html_visual` item the apps already read, with one more field, `artifact`.
A visual made before this change has no such field: draw it as today.

```json
{
  "id": "itm_0193...", "thread_id": "thr_1", "run_id": "html_render", "ordinal": 12,
  "created_at_ms": 1766500000000, "updated_at_ms": 1766500060000,
  "kind": {
    "type": "html_visual",
    "title": "Focus this week",
    "html": "<!doctype html>...",
    "height_px": 420,
    "artifact": {
      "id": "art_0193f0c2a1b27c3d8e4f5a6b7c8d9e0f",
      "kind": "chart",
      "state": "ready",
      "version": 3,
      "version_count": 3,
      "design": "fondation"
    }
  }
}
```

- `id` is stable. An update writes the same item again: same item id, same `ordinal`, a new
  `updated_at_ms`. There is never a second card, except when the person removed the first one
  ("Edit from here"): the next update then makes one new card for the same artifact.
- `kind`: `page`, `report`, `chart`, `table`, `diagram`, `dashboard`, `form`, `app`. Treat an unknown
  value as `page`.
- `version`: the version `html` holds, 0 while there is none. `version_count`: versions still kept.
- `design`: `fondation`, or `own` for a page with its own identity (no tokens, no blocks).

### States

| `state` | `version` | `html` | The card |
|---|---|---|---|
| `creating` | 0 | a one-line page for older apps | title and a working state, no page |
| `ready` | 1 or more | the current version | the page |
| `updating` | 1 or more | the last good version | the page, and a working state |
| `failed` | 0 | a one-line page for older apps | title and `error` |
| `failed` | 1 or more | the last good version | the page, and `error` |

`error` is one plain sentence, present only in `failed`. Treat an unknown state as `ready`.
When a turn ends, is stopped, or the daemon restarts, a card left in `creating` or `updating`
becomes `failed` with "The agent stopped before it finished."

### Routes

Same access rules as the other `GET /api` routes, local or through the remote connection.

`GET /api/artifacts/{id}`: state and versions, oldest first.

```json
{
  "id": "art_0193...", "thread_id": "thr_1", "title": "Focus this week", "kind": "chart",
  "design": "fondation", "state": "ready", "error": null, "version": 3,
  "updated_at_ms": 1766500060000,
  "versions": [
    { "version": 1, "title": "Focus", "bytes": 1840, "height_px": 420, "created_at_ms": 1766500000000 },
    { "version": 3, "title": "Focus this week", "bytes": 2210, "height_px": 420,
      "created_at_ms": 1766500060000, "note": "Added Sunday" }
  ]
}
```

`GET /api/artifacts/{id}/versions/{n}`: one version, with the page ready to load.

```json
{
  "id": "art_0193...", "version": 1, "title": "Focus", "kind": "chart", "height_px": 420,
  "created_at_ms": 1766500000000, "note": null, "html": "<!doctype html>..."
}
```

A version no longer kept, or an unknown id, answers 404
`{"error":"This version is no longer kept.","reason":"not-found"}`.
The page is always a JSON field. No route serves it as `text/html`: a page opened from the daemon's
address would share its origin.

### Limits and retention

- 1 MiB per version, 20 versions and 16 MiB per artifact, 512 MiB for all artifacts. The oldest
  versions go first, the current one never.
- An artifact is deleted with its chat, at the next sweep (start of the daemon, then every 6 hours),
  unless a fork still shows it.
- A fork shows the same artifact until its first update, which gives it a copy with a new id.

### Asking for a change

A change is a normal message to the thread. The app adds one line after the person's words:

```
Make the bars weekly.

[Artifact art_0193f0c2a1b27c3d8e4f5a6b7c8d9e0f, version 3, "Focus this week"]
```

With a block (tap and hold, second step), from `window.fondation.blockAt(x, y)`:

```
[Artifact art_0193..., version 3, "Focus this week", block "Focus per day" (block-2)]
```

The app shows this line as a chip, not as text. The agent reads the source with `html_read` and
answers with `html_render` and the same `artifact_id`.

### The page

Load it as today, from the string with `baseURL: nil`. It carries its own security policy, tokens and
blocks. The page background is clear: the app paints `DataSurface.page` or `card` behind it.

While the page is open, on every theme, accent, appearance or text size change, run
`ArtifactTokens.setThemeScript(scheme, textScale:)`. `textScale` is 1 at the standard size
(`UIFontMetrics(forTextStyle: .body).scaledValue(for: 17) / 17`). Run it once after the load too.
The page then receives a `fondationtheme` event. A page with `design: "own"` ignores the script.

Forms: a `fd-form` shows its button only when the web view has a script message handler named
`fondationArtifact`. The message is `{"type":"form","name":"trip","values":{"city":"Lisbon"}}`. It
comes from an untrusted page: show it as a draft in the composer, never send it, and accept nothing
else from this handler. On Android the same message goes to `window.fondationArtifact.postMessage`.

### Isolation

What the page cannot do, checked with a hostile page in WKWebView and Chromium: read the daemon, its
token, a file or another artifact; use `fetch`, `XMLHttpRequest`, `WebSocket`, `sendBeacon`, a worker,
a frame, a form target, storage or cookies.

What the policy cannot stop is a navigation (`location.href = ...`, a tapped link). The app must:

- in `decidePolicyFor`, allow only the first load of the string (`about:blank`) and in-page anchors;
- cancel everything else; for a link the person tapped with `https`, `http` or `mailto`, ask first, with the
  full address, then open it outside the page (as `TimelineMcpCards.swift` does);
- never add a user script, a cookie store or a handler that gives the page more than the form message;
- use a non-persistent data store.

A page that names `https://` resources may still load scripts, styles, pictures, fonts and media over
`https`, as before this change. Requests, frames and `http` stay closed for it too.

## 2. Tokens and blocks

- `artifacts/web/tokens.css` is made from `FStyle`, `DataPalette` and `DataStyle` by
  `ArtifactTokensTests`, which fails when they differ. It holds the phone's values; the Mac pushes its
  own with `setThemeScript`.
- Attributes on `<html>`: `data-fd-theme` (absent, `claude`, `codex`), `data-fd-mode` (absent follows the
  system, `light`, `dark`). `--fd-text-scale` scales every size: the blocks use `rem`.
- Blocks: `fd-card`, `fd-metrics`, `fd-chart`, `fd-table`, `fd-flow`, `fd-timeline`, `fd-form`, `fd-note`. Their
  markup is in `BLOCK_GUIDE` (`visual_tools.rs`), which agents get from `html_preview` without `html`.
- A chart shows its values in a line above the plot; touching the plot reads another point.
- Test page: `design/artifacts/blocks.html#theme=claude&mode=dark&scale=1.6`.
- Agents get the same short rules everywhere (`DESIGN_RULES`): a session note for Claude, Codex and ACP
  agents, the system prompt for native bots.

## 3. Media

### The item

New item type `media`. Apps that do not know it show nothing, as for every unknown type.

```json
{
  "type": "media",
  "caption": "Two drafts of the home screen",
  "media": [
    {
      "media_type": "image", "hash_blake3": "9f2c...", "filename": "home.png",
      "mime": "image/png", "size_bytes": 482113, "width": 1206, "height": 2622,
      "alt": "The home screen in dark mode", "caption": "Draft A"
    }
  ]
}
```

```json
{
  "type": "media",
  "media": [
    {
      "media_type": "video", "hash_blake3": "77ab...", "filename": "demo.mp4", "mime": "video/mp4",
      "size_bytes": 18350080, "width": 1080, "height": 1920, "duration_ms": 42000,
      "poster": { "hash_blake3": "c01d...", "filename": "poster.jpg", "mime": "image/jpeg", "size_bytes": 88211 }
    }
  ]
}
```

```json
{
  "type": "media",
  "media": [
    {
      "media_type": "audio", "hash_blake3": "5e10...", "filename": "note.m4a", "mime": "audio/mp4",
      "size_bytes": 912344, "duration_ms": 61500, "waveform": [4, 18, 62, 100, 71]
    }
  ]
}
```

- Images sent together are one item. A video or an audio file is always alone in its item.
- `width` and `height` are the displayed size, rotation applied. An image always has them. A video
  has them unless its header is unusual: use 16:9 then.
- `poster` and `waveform` (about 48 levels, 0 to 100) may be missing: draw the plain card.
- `alt` is the VoiceOver label. Without it, use the caption, then the filename.

### Reading a file

`GET /api/media/files/{hash}/{filename}` (and `HEAD`): the file with its own `Content-Type`. It answers
`Range: bytes=a-b`, `a-` and `-n` with 206 and `Content-Range`, a start past the end with 416, and supports
`If-Range` and `If-None-Match` with the `ETag`. The bytes behind a hash never change: cache them. Percent-encode
the filename; it only gives players an extension. Only images, video and audio leave by this route.
`GET /api/assets/{hash}` reads ranges too, with type `application/octet-stream`.

Players: `AVURLAsset` cannot use the remote connection by itself. Use a custom scheme and an
`AVAssetResourceLoaderDelegate` that turns each `loadingRequest.dataRequest` into a ranged request through
the app's own client.

404 `{"error":"This file is no longer kept.","reason":"not-found"}`.

### Transcript

Only when the person asks. `POST /api/media/transcripts/{hash}` starts it and answers 202; `GET` reads the state.

```json
{ "state": "none" }
{ "state": "working", "progress": 0.4 }
{ "state": "ready", "engine": "whisper", "segments": [ { "start_ms": 0, "end_ms": 55100, "text": "..." } ] }
{ "state": "failed", "error": "This file has no sound that can be read." }
```

Poll every second while `working`. Optional query on `POST`: `engine` (`whisper`, `apple`, `cloud`), `language`
(`en`, `fr`), and `provider`, `model` for `cloud`. Without `engine`: the installed local model, else the Mac's own.
Never the cloud unless asked. An `engine` in the query makes the transcript again. One hour at most.
Segments are up to one minute long and end on a silence. A picture answers 415.

### Limits

- 20 files per call. Image 64 MB, audio 256 MB, video 1 GB.
- PNG, JPEG, GIF, WebP, HEIC, AVIF, BMP, TIFF; MP4, MOV; M4A, MP3, AAC, WAV, FLAC, AIFF, CAF. The type
  comes from the bytes, never from the name. WebM, Ogg and SVG are refused with the format to use.
- A path must lie, once every link is followed, in the thread's folder, its project or the temporary
  folders. When one file is refused, nothing is sent and the agent reads why.
- Files are copied when they are sent and deleted with the last chat that shows them (same sweep).

## 4. Agent tools

| Tool | Arguments | Answer |
|---|---|---|
| `html_render` | `title`, `kind`, `html`, `artifact_id`, `note`, `height`, `design`, `failed_reason` | `rendered`, `artifact_id`, `version`, `state`, `contentHeight`, `warnings` |
| `html_read` | `artifact_id`, `version` | the list above, `read_version`, `html` as the agent wrote it |
| `html_preview` | `html`, `height` | errors and warnings; without `html`, the blocks |
| `media_send` | `files: [{path, alt, caption}]`, `caption` | `sent: [{item_id, type, ...}]` |

`html_render` without `html` announces a page (`creating`, or `updating` with an `artifact_id`). The same
page twice is not a new version. An agent can only touch the artifacts of its own chat.

Every agent session gets these four tools from the server `fondation-visuals`
(`/mcp/visuals/{thread_id}`, `crates/fondation-remote/src/visual_mcp.rs`), with the token of its chat: a page or
a file goes to that chat, whatever the arguments say. Native bots get them from their engine.

## 5. Swift files to change

Paths from `apple/`; the kit is `Packages/FondationKit/Sources/FondationKit/`.

**Model**
- `Models.swift`: `TurnItemKindDTO` gets `artifact` and `media`, both optional; `caption` for the group.

**Card**
- `SharedViews.swift` (`case "html_visual"`, and the web view near line 76): the Cover card when `artifact` is
  present, today's view otherwise; new `case "media"`.
- `MobileThreadAHtmlRender.swift`: the same card on iPhone and iPad.
- `Apps/FondationMac/Sources/MacChrome.swift` and `Apps/FondationMobile/Sources/MobileChrome.swift`: add
  `"media"` to the list of standalone item types.
- New: a snapshot cache keyed by artifact id, version, theme, accent, appearance and text scale.
- A new `updated_at_ms` on the same item id must refresh the card in place.

**Viewer**
- New, one for both platforms: navigation rules of section 1, live tokens, version list, comparison one
  above the other, form draft, share, copy and save. The zoom transition and swipe to close on
  iPhone and iPad; a window on the Mac.
- `TimelineMcpCards.swift`: reuse its link confirmation.

**Media**
- `MarkdownThreadB2Media.swift`, `MarkdownVideoPreview.swift`, `MarkdownImageBlock.swift`: one media card for
  these and for the `media` item.
- New: the resource loader above, and one audio player that lives outside the chat view, with the audio
  background mode and Now Playing on iPhone.

**Tokens**: `ArtifactTokens.swift` is ready.
