# The client core

`crates/fondation-client-core` is the Rust library under the Android and Windows apps: connection,
pairing, account, live stream, offline cache, commands. An app draws what it reads from the core
and calls it back. The Swift apps do not use it; they are its reference.

| Language | Bindings | Made by |
| --- | --- | --- |
| Kotlin | `uniffi.fondation_client_core`, module `:core-bindings` | `scripts/client-core/build-android.sh` |
| C# | `uniffi.fondation_client_core`, project `Fondation.Core` | `scripts/client-core/windows-smoke.ps1`, or `gen-bindings.sh csharp` |

Rules for every call:

- One `FondationClient` per data folder. Make it off the UI thread.
- Slow calls are `suspend` in Kotlin and `Task` in C#. The others return at once.
- Observers are called on threads of the core. Do little there, and hold the client weakly.
- Errors are `ClientException`. `Revoked` and `Unauthorized` also come as a state change where they end the
  connection. A malformed argument is `Server` with code 400, and nothing was sent.
- Nothing an app gets from the core holds a token.

The examples use `client`, an attached `FondationClient`.

## Attach

```kotlin
val client = FondationClient(dataDir, secureStore, observer, logger)
client.pair(link)                      // or attach(url, null), attachViaConnect(machineId)
client.start()                         // live events, reconnects by itself
```

On a PC, the app sits beside its daemon and needs no pairing:

```csharp
var client = new FondationClient(dataDir, secureStore, observer, logger);
try { await client.AttachLocal(null, null); }        // or a port, or a data folder
catch (ClientException.Network) { }                  // not running yet: Start waits for it
client.Start();
```

`attach_local` follows the data folder: `daemon.json` gives the port, `api-token` the token. The token
stays in memory and goes to `127.0.0.1` only, once what listens there has answered with the identity of
the folder. A daemon that restarts on another port, or with another token, is found again. A daemon that
listens on another address only (`--host ::1`) is not. On Android the call is `InvalidState`.

## Any route: `request`

```kotlin
val r = client.request(RequestMethod.GET, "/api/search", listOf(QueryItem("q", text)), null, RequestOptions())
val hits = Json.decodeFromString<List<SearchHit>>(r.bodyJson!!)
```

```csharp
var r = await client.Request(RequestMethod.Post, $"/api/threads/{id}/edit-from-here", [],
    """{"ordinal":12,"revert_files":false}""", new RequestOptions(timeoutMs: 30_000, anyStatus: true));
if (r.status == 409) ShowBusy(r.bodyJson ?? r.bodyText);
```

- The same on a direct attach and through Fondation Connect.
- `path` is a path of the daemon: no host, no query (use the list), no `..`. Encode an id that can hold a `/`.
- An answer outside 2xx is `ClientException.Server` with the daemon's message. With `anyStatus` it is returned:
  use it when the refusal carries data. A 401 is always an error.
- After a `Network` error the daemon may have run the call. Send a command again with the same
  `idempotency_key`.
- An answer that comes after the client moved to another machine is an error, never data of the wrong one.

`accountRequest` does the same for the account service (`/v1/...`), with the session of the signed-in
account, refreshed when needed. Routes under `/v1/auth/` and `/v1/relay/` are closed: the core does them.

```kotlin
val account = client.accountRequest(RequestMethod.GET, "/v1/account", emptyList(), null, RequestOptions())
```

## Files and images: `requestBytes`

```kotlin
val transfer = Transfer(object : TransferObserver {
    override fun onProgress(phase: TransferPhase, done: ULong, total: ULong?) = progress.tryEmit(done)
})
val body = RequestBody.File("image/png", file.path)
val query = listOf(QueryItem("filename", file.name), QueryItem("mime", "image/png"))
client.requestBytes(RequestMethod.POST, "/api/assets", query, body, BytesOptions(), transfer)
// transfer.cancel() ends it with ClientException.Cancelled
```

```csharp
var got = await client.RequestBytes(RequestMethod.Get, $"/api/assets/{hash}", [], null,
    new BytesOptions(folder: cacheDir), null);
if (got.filePath is { } path) Open(path); else Show(got.data!);
```

Up to 4 MiB (`maxInMemory`) comes in `data`; more goes to a new file in `folder`, which is then the app's.
Without a folder a larger answer is refused. There is no total time limit, only one on silence
(`idleTimeoutMs`, 60 s). The daemon has its own limits: `/api/assets` takes 2 MB.

## Stream events: `subscribeEvents`

The shell and the open threads are kept by the core (`ShellChanged`, `TimelineDelta`). Everything else
comes as JSON, for the names an app asks for:

```kotlin
client.subscribeEvents(listOf("bot.*", "settings_updated", "terminal_grid_diff"))
// in the observer
when (event) {
    is ClientEvent.StreamResynced -> bots.reload()
    is ClientEvent.StreamEvent -> if (event.name == "bot.updated") bots.apply(event.payloadJson)
    else -> {}
}
```

```csharp
case ClientEvent.StreamResynced: bots.Reload(); break;
case ClientEvent.StreamEvent e when e.name == "bot.updated": bots.Apply(e.payloadJson); break;
```

A name is exact, a prefix (`bot.*`), or `*` for all but the timeline's own. The name is the `type` of an
event, or the frame name of another frame (`command_output_chunk`...).

**The rule after a reconnection** is the one of the Apple apps. The daemon keeps no backlog: what happened
while the link was down is not sent later. `StreamResynced` comes at each new stream, when the daemon
skipped events, and when the app was so slow that 4096 events (or 16 MiB) waited: those are replaced by it.
Events before it may be missing; every event after it is newer and in order. So: read your list again at
`StreamResynced`, then apply events.

## Other WebSockets: `openSocket`

```kotlin
val query = listOf(QueryItem("threadId", threadId), QueryItem("tabId", tabId))
val socket = client.openSocket("/api/preview-stream/ws", query, SocketOptions(), object : SocketObserver {
    override fun onMessage(message: SocketMessage) = when (message) {
        is SocketMessage.Binary -> draw(message.data)
        is SocketMessage.Text -> control(message.text)
    }
    override fun onClosed(code: UShort?, reason: String) = showEnded(code)   // last call, once
})
socket.sendText("""{"type":"ack"}""")
```

```csharp
using var socket = await client.OpenSocket($"/api/devices/{id}/stream", [new QueryItem("fps", "30")],
    new SocketOptions(slowRule: SlowRule.Wait), observer);
```

One connection, never reopened: the screen opens another and says again what it wants. It closes when the
client attaches elsewhere. When the app is slow (256 messages or 8 MiB wait):

- `Wait` (default): the core stops reading. Nothing is lost here, and the daemon applies its own rule
  (a device stream restarts at a key frame). Use it for video.
- `DropOldestBinary`: old pictures go, texts never. `dropped()` counts them. For pictures that stand alone.

Through Connect, a socket left unread also slows the other calls for up to 5 s, then it is closed alone.
Terminals need no socket: they are `/api/terminals` routes and `terminal_grid_diff` events.

## Lists and timelines

`shell()` has the machine, its projects and every active thread, with all the fields the Apple lists show.
`timeline(threadId)` has the items: `kind`, `text`, and in `details` the fields of the item, flat and
optional as in the Swift model. `itemType` says which are set.

```kotlin
val d = item.details
if (item.itemType == "command_execution" && d?.exitCode != null) badge(d.exitCode)
// heavy or unknown content stays in the JSON of the item
val html = JSONObject(client.timelineItemJson(threadId, item.id)!!).getJSONObject("kind").optString("html")
```

```csharp
foreach (var item in client.Timeline(threadId).Where(i => i.itemType == "file_change"))
    AddRow(item.details!.path!, item.details.added ?? 0, item.details.removed ?? 0);
```

`cached` items come from the last visit, before the daemon answered: show them, do not act on them. They have no
raw JSON.

## Long threads, several threads

```kotlin
client.openThread(id)                          // newest 80 items, then live
val page = client.threadPage(id)!!
if (page.hasEarlier) client.loadEarlier(id)    // 80 more, answers whether older ones remain
client.loadAround(id, hit.ordinal)             // a search hit far back: may leave a gap
page.gaps.forEach { drawDottedLine(before = it.itemId, missing = it.missing) }
client.loadGap(id, page.gaps.first().itemId)   // 200 at a time
```

```csharp
await Task.WhenAll(client.OpenThread(left), client.OpenThread(right));   // each lives on its own
client.CloseThread(left);
```

Up to 32 threads are open at once; past that the least recently used closes (`timeline` is empty, open it again).
`threadPage` also has the thread itself (settled ones too), the steers not read yet and the checkpoints that
can be restored.

## A timeline ready to draw: `feedTimeline`

`TimelineModel` (`logic/timeline`) turns items into rows: grouping, folds, texts, actions. `feedTimeline` brings a
model up to date with an open thread, and reads again only what changed. `update()` then gives the rows that moved.

```kotlin
val model = TimelineModel(options, TimelineFolds())
client.openThread(id)
// after openThread, then at each TimelineDelta of this thread, 25 times a second at most, off the main thread
val feed = client.feedTimeline(id, model)      // open: false when the thread was closed; cached: offline copy
val u = model.update()
rows.subList(u.from.toInt(), (u.from + u.removed).toInt()).run { clear(); addAll(u.rows) }
```

An item of the offline copy gives the same row, without the pages of the tools (`html`).

## Read state

Kept on the device, as in the Apple apps:

```kotlin
client.markThreadVisited(id)     // the thread is on screen; again when activity comes while it is
client.markThreadUnread(id)      // "Mark unread"
val done = thread.unread && thread.status == "completed"
```

```csharp
row.ShowDot = thread.markedUnread;
```

`unread`: activity after the last visit (the iPhone's "Done"). `markedUnread`: set by hand, gone at the next
visit (the Mac's dot). For a list read with `request`: `isThreadUnread(id, lastSeq)`.

## Tests

`cargo test -p fondation-client-core` runs against a real daemon in the test process, directly and through
a stand-in of the Connect relay (`tests/support/rig.rs`). `attach_local` against the program itself:
`cargo build -p fondationd && cargo test -p fondation-client-core --test local -- --ignored`.
