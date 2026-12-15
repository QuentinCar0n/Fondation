# Veille T3 Code : 2026-12-14

- Dépôt T3 : `9f09d97faa` (66 commit(s) depuis le dernier passage)
- App T3 installée : T3 Code (Beta).app 0.1.15 (0.1.15)

## Couverture Fondation

| Surface | Couvert | Total | % | Semaine passée |
|---|---|---|---|---|
| Libellés desktop/web → Mac | 4645 | 8624 | 53.9 % | 42.5 % |
| Libellés mobile → iOS | 3239 | 4454 | 72.7 % | 67.6 % |
| Libellés Electron → Mac | 35 | 134 | 26.1 % | 25.4 % |
| Commandes de raccourcis | 92 | 96 | 95.8 % | 95.8 % |
| Modèles du manifeste | 7 | 16 | 43.8 % | 43.8 % |

## Nouveautés T3 depuis le dernier passage

### Libellés web : +0 / -1 / ~0
Retirés chez T3 (à retirer ou garder chez nous) : `917a4fde1c0f4874`

## Commits T3 par zone

### apps/web (30)
- 2026-12-14 `9627828513` fix(web): items lifted to 10 with Backspace keep their nested items in the composer (#56109)
- 2026-12-14 `8cc6bfaea3` fix(web): find a Turkish dotted capital I typed as a plain i in PDF find (#56111)
- 2026-12-14 `7e935590a0` fix(web): a text generation model chosen for one environment stays on that environment (#56108)
- 2026-12-14 `f5ddf59a31` fix(web): Files panel retries a save that failed while disconnected once it reconnects (#56115)
- 2026-12-14 `c630a067e7` fix(web): PR panel file and line counts follow the app language (#56091)
- 2026-12-14 `8b0ef42fec` fix(web): stopping a simulator from the Device picker closes its tab (#56086)
- 2026-12-14 `0bedb493c9` fix(web): numbered items under a line of text are sent as a list (#56079)
- 2026-12-14 `db9506a781` fix(web): compaction token counts follow the app language (#56064)
- 2026-12-14 `b5d79cfb35` fix(web): keep threads anchored at the last user message as images load (#55894)
- 2026-12-14 `57891c20e0` perf(web): pull request tab icons no longer re-render on thread shell updates (#56068)
- 2026-12-14 `c7accae9b2` perf(web): link pull request dialog no longer re-renders on streaming shell ticks (#56069)
- 2026-12-14 `7f5ad93b4b` fix(web): keep nested items under a composer list item split off as 10 (#56054)
- 2026-12-14 `d3589e5bec` perf(web): stop counting notebook source lines at the preview height cap (#56044)
- 2026-12-14 `cd289b9f50` fix(web): join Windows file paths with a single separator at the drive root (#56043)
- 2026-12-14 `df8cda9094` fix(web): refocus terminal find input when the find shortcut is pressed inside it (#56055)
- 2026-12-14 `e0f8becf5f` fix(web): a question prompt no longer discards a voice note being recorded (#56073)
- 2026-12-14 `3fd0849194` fix(web): pasting a numbered list into item 9 keeps nested items under item 10 (#56057)
- 2026-12-14 `a39da6ae6d` fix(web): long review findings no longer end in half a flag or joined emoji (#56048)
- 2026-12-14 `71b792f1ae` revert(client-runtime): keep thread groups together while members work (#56067)
- 2026-12-14 `f61d819751` fix(web): Auto balance counts linked machines when checking attached threads (#56052)
- 2026-12-14 `4d12415794` perf(web): speed up Copy for Chat on ASCII tables (#56041)
- 2026-12-14 `669aea9afb` fix(web): a starting subagent no longer takes the keyboard from a side chat (#56049)
- 2026-12-14 `06dc45464f` perf(web): host pressure agent rows no longer re-render on streaming shell ticks (#56002)
- 2026-12-14 `0a4ca6240f` perf(web,mobile): thread workspace picker no longer re-renders on streaming shell ticks (#56003)
- 2026-12-14 `f13cb95093` fix(web): pasted double underscores no longer turn into bold (#56036)
- ... et 5 autres

### apps/server (27)
- 2026-12-14 `99085e4924` test(server): migrate provider, textGeneration, and usage tests off mock soup allowlist (#55858)
- 2026-12-14 `94fc14678a` fix(server): scheduled worktree runs keep every tracked repository (#56099)
- 2026-12-14 `f3e166da56` fix(server): deleted threads leave the Live Activity even across a restart (#56090)
- 2026-12-14 `f8a05dd285` fix(server): a settle script waiting its turn no longer runs in the folder its thread moved to (#56077)
- 2026-12-14 `acdc69d7a0` test(server): migrate remaining server domain and benchmark tests off mock soup allowlist (#55924)
- 2026-12-14 `b5d79cfb35` fix(web): keep threads anchored at the last user message as images load (#55894)
- 2026-12-14 `8f4bf760ed` test(server): migrate root server tests off mock soup allowlist (#55897)
- 2026-12-14 `2dd5ee96c8` test(server): migrate cli, speech, process, and terminal tests off mock soup allowlist (#55874)
- 2026-12-14 `ef8f9935bc` test(server): migrate MCP tests off mock soup allowlist (#55849)
- 2026-12-14 `eadde95c0b` test(server): migrate project and preview tests off mock soup allowlist (#55781)
- 2026-12-14 `0cad31c5f2` test(server): migrate git, vcs, workspace, workflow, and issue tests off mock soup allowlist (#55886)
- 2026-12-14 `67aee0a791` test(server): migrate cloud and peer tests off mock soup allowlist (#55826)
- 2026-12-14 `50492df0bf` perf(server): automatic pull skips the base comparison for branches without an upstream (#56074)
- 2026-12-14 `1f66d9c809` fix(server): update ScheduledTaskHarness imports and migrate new scheduled task test (#56098)
- 2026-12-14 `889a6d7d1b` test(server): migrate pullRequest and scheduledTasks suites onto real services (#55751)
- 2026-12-14 `419f4c8070` fix(server): scheduled worktree tasks in a plain folder with repositories get a worktree (#56075)
- 2026-12-14 `c40ea9e92a` fix(server): show skills installed in the active Antigravity profile (#56058)
- 2026-12-14 `8e17edfbc9` perf(server): skip unchanged index writes while replies stream (#54744)
- 2026-12-14 `292901010e` feat: TanStack Source no longer needs a feature flag (#55968)
- 2026-12-14 `d6934c2db4` perf(server): stop repeating Git probes for unchanged projects without remotes (#56034)
- 2026-12-14 `e95a2e14c1` fix(server): count Codex prompt suggestions in usage totals (#56045)
- 2026-12-14 `b15f0741c3` fix(server): a covered settle script stops being retried on every thread change (#56037)
- 2026-12-14 `b1b101fc60` perf(server): skip completed runs when sending to a long thread (#56022)
- 2026-12-14 `81a4626be1` fix(pairing): skip RFC 2544 198.18.0.0/15 TUN addresses in pairing links (#55960)
- 2026-12-14 `a8a907d3cc` fix(server): show npm's real error when a provider update fails (#56029)
- ... et 2 autres

### oxlint-plugin-t3code (9)
- 2026-12-14 `99085e4924` test(server): migrate provider, textGeneration, and usage tests off mock soup allowlist (#55858)
- 2026-12-14 `acdc69d7a0` test(server): migrate remaining server domain and benchmark tests off mock soup allowlist (#55924)
- 2026-12-14 `8f4bf760ed` test(server): migrate root server tests off mock soup allowlist (#55897)
- 2026-12-14 `2dd5ee96c8` test(server): migrate cli, speech, process, and terminal tests off mock soup allowlist (#55874)
- 2026-12-14 `ef8f9935bc` test(server): migrate MCP tests off mock soup allowlist (#55849)
- 2026-12-14 `eadde95c0b` test(server): migrate project and preview tests off mock soup allowlist (#55781)
- 2026-12-14 `0cad31c5f2` test(server): migrate git, vcs, workspace, workflow, and issue tests off mock soup allowlist (#55886)
- 2026-12-14 `67aee0a791` test(server): migrate cloud and peer tests off mock soup allowlist (#55826)
- 2026-12-14 `889a6d7d1b` test(server): migrate pullRequest and scheduledTasks suites onto real services (#55751)

### packages/client-runtime (6)
- 2026-12-14 `7e935590a0` fix(web): a text generation model chosen for one environment stays on that environment (#56108)
- 2026-12-14 `db9506a781` fix(web): compaction token counts follow the app language (#56064)
- 2026-12-14 `b5d79cfb35` fix(web): keep threads anchored at the last user message as images load (#55894)
- 2026-12-14 `a302be94a7` fix(client-runtime): project action no longer closes its terminal on the first click (#56070)
- 2026-12-14 `71b792f1ae` revert(client-runtime): keep thread groups together while members work (#56067)
- 2026-12-14 `0a4ca6240f` perf(web,mobile): thread workspace picker no longer re-renders on streaming shell ticks (#56003)

### apps/mobile (5)
- 2026-12-14 `9f09d97faa` fix(mobile): an interrupted model change no longer shows an error dialog (#56102)
- 2026-12-14 `db9506a781` fix(web): compaction token counts follow the app language (#56064)
- 2026-12-14 `b5d79cfb35` fix(web): keep threads anchored at the last user message as images load (#55894)
- 2026-12-14 `71b792f1ae` revert(client-runtime): keep thread groups together while members work (#56067)
- 2026-12-14 `0a4ca6240f` perf(web,mobile): thread workspace picker no longer re-renders on streaming shell ticks (#56003)

### packages/shared (4)
- 2026-12-14 `0127abf642` perf(shared): scan only the current line when expanding Markdown list tabs (#56080)
- 2026-12-14 `b5d79cfb35` fix(web): keep threads anchored at the last user message as images load (#55894)
- 2026-12-14 `292901010e` feat: TanStack Source no longer needs a feature flag (#55968)
- 2026-12-14 `81a4626be1` fix(pairing): skip RFC 2544 198.18.0.0/15 TUN addresses in pairing links (#55960)

### apps/mobile-nitro (4)
- 2026-12-14 `d0e96085c3` fix(mobile-nitro): renaming a thread group keeps its icon and color (#56084)
- 2026-12-14 `b5d79cfb35` fix(web): keep threads anchored at the last user message as images load (#55894)
- 2026-12-14 `0a4ca6240f` perf(web,mobile): thread workspace picker no longer re-renders on streaming shell ticks (#56003)
- 2026-12-14 `0eab39a4a6` fix(mobile-nitro): editing a queued message keeps /usage-limits and /clear as message text (#56026)

### infra (3)
- 2026-12-14 `d72d1eef16` perf(relay): Android deliveries skip jobs a newer one replaces (#55878)
- 2026-12-14 `e957cbaef3` fix(relay): match the PlanetScale cluster at PS-640 (#56082)
- 2026-12-14 `d2474ef13e` perf(relay): account deletion no longer scans every delivery attempt (#55877)

### docs (3)
- 2026-12-14 `292901010e` feat: TanStack Source no longer needs a feature flag (#55968)
- 2026-12-14 `71b792f1ae` revert(client-runtime): keep thread groups together while members work (#56067)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/contracts (2)
- 2026-12-14 `b5d79cfb35` fix(web): keep threads anchored at the last user message as images load (#55894)
- 2026-12-14 `292901010e` feat: TanStack Source no longer needs a feature flag (#55968)

### evals (2)
- 2026-12-14 `b6d2b6a213` fix(provider-core): shorten thread titles while keeping key details (#56056)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-core (2)
- 2026-12-14 `b6d2b6a213` fix(provider-core): shorten thread titles while keeping key details (#56056)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-pi (2)
- 2026-12-14 `16d62dfe67` fix(provider-pi): cancel unread steers when Pi exits (#56040)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### apps/desktop (2)
- 2026-12-14 `81a4626be1` fix(pairing): skip RFC 2544 198.18.0.0/15 TUN addresses in pairing links (#55960)
- 2026-12-14 `2ae14db25c` perf(desktop): prepare macOS updates and stop device helpers during shutdown (#56015)

### scripts (1)
- 2026-12-14 `94fc14678a` fix(server): scheduled worktree runs keep every tracked repository (#56099)

### packages/provider-acp (1)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-acp-registry (1)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-cursor (1)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-fx (1)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-kiro (1)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-muse (1)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-opencode (1)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

### packages/provider-testing (1)
- 2026-12-14 `68e94006ff` refactor(providers): drop the obsolete V2 suffix from adapters (#55591)

## Manques actuels (extrait)

<details><summary>Libellés desktop absents du Mac : 3979</summary>

- `a412efdadf33bfca` : 'This model accepts audio. You can turn on raw audio in Voice settings.'
- `fb3692e31c480e22` : 'Record audio'
- `e5b62c3f63ffccc9` : 'Attach a recording instead of transcribing it when the model supports audio.'
- `50b334d6f70f8d11` : 'Raw audio'
- `80b5e637e4e2b99b` : 'Comments must be anchored to a line within the diff.'
- `d168aa43f84324d6` : 'Check project and base branch'
- `c3190af064a382a4` : 'Stopped by user'
- `0d152217ba893473` : 'Stopped by the provider'
- `24356fad345e8d70` : 'Counting objects'
- `e737c118a8c08369` : 'Receiving objects'
- `ece7c59acc26a52f` : 'Resolving deltas'
- `72ff7998c0bc5796` : 'Checking out files'
- `f999afca00c8768e` : 'Stalled'
- `c1e039b61ec84041` : "Your organization's Claude settings turn auto mode off."
- `d9d985895fec59a3` : 'Your Claude settings turn auto mode off.'
- `ee9ff58cbf4e181d` : "This project's Claude settings turn auto mode off."
- `4066a6fa46581d96` : "Claude's settings turn auto mode off."
- `5d32a2f2dc3fa825` : 'Use default'
- `6df173423afc9e8e` : 'Before the cache expires (beta)'
- `173fdc5b4643db9d` : 'Not installed on this machine.'
- `844111bf06abda7b` : 'Needs Keychain access to read its cookies.'
- `5200d1e06ba2b6af` : 'No encryption key in your Keychain. Sign in to that browser once, then retry.'
- `5ca851d41763ed6e` : 'Give T3 Code Full Disk Access in System Settings → Privacy & Security, then retry.'
- `0014fd338f658c7e` : 'Quit the browser first so its cookie database can be read.'
- `a9c9b92f663fa340` : "Importing from this browser isn't possible on this platform."
- `d8429a8868b599d8` : 'The system keyring could not be accessed. Make sure your desktop keyring is running and unlocked, then retry.'
- `a243612ac78996e2` : 'That browser is no longer available to import from.'
- `9079cb6102d596dd` : 'That browser profile no longer exists.'
- `170738dcd2f8ec5b` : 'The target profile could not be opened.'
- `b9180a40ba90af63` : "The cookies were imported, but the new profile couldn't be saved. Try again."
- `912e399e7987bff4` : "You've reached the profile limit. Delete a profile or import into an existing one."
- `809440738e384f2e` : "The browser's cookie database could not be read."
- `9596ea2497ab3328` : 'Add a Bitbucket token in Settings → Source control & issues.'
- `a279312cbf1d834e` : 'Waiting in the original thread'
- `f41c35d5ff8f3efe` : 'Closed without sending'
- `d07e2b7e8fb4477a` : 'The file could not be loaded. Reconnect and try again.'
- `efae3b7c2acd13c8` : 'Preview cancelled.'
- `3e707505cd7d6d4c` : 'Streaming file previews are unavailable in this runtime.'
- `127f416f5b8ac336` : 'macOS can include local agents and their tools in T3 Code’s memory total.'
- `1dde5015333c008e` : 'reopened this'
- `9ab86e201b2ca9e1` : 'added a label'
- `01fbee32560fd36f` : 'removed a label'
- `6e23c5cd99081fc7` : 'assigned someone'
- `007d60ba5506e8a4` : 'unassigned someone'
- `64629676edaa5096` : 'renamed this'
- `3a5a0fec59ad0d3d` : 'referenced this'
- `1436d705d1050f37` : 'changed the state'
- `1076a1951e6b3b7a` : 'Writing to this tracker needs the source-control write scope.'
- `926484cbb3c88023` : "This issue is outside every project's own scope, so it is read-only here."
- `9cc3c721b0c8d818` : 'Not known yet whether it is linked'
- `925784e5630d12ab` : 'This app is not connected to it'
- `e4e3a0e32860a38a` : 'Your session there cannot create pairing codes'
- `82410ee7e0b0a43f` : 'No address another machine can reach'
- `9734646e5b74dc5a` : 'Pairing code refused'
- `b85b2b5b53c9a874` : 'Another environment answered'
- `8e4409d2062d8f3d` : 'Could not get a pairing code there'
- `3286abe604774ebb` : 'Waiting for an answer in the original thread'
- `20f581223726cde5` : 'Could not link: the other environment refused'
- `c60676440f8e2566` : 'It may have been deleted there.'
- `932382623564401f` : 'Paste the full pull request URL; this thread has no repository to resolve the number against.'
- `9ce864da2f04844a` : 'thumbs up'
- `2509339fe338e38f` : 'thumbs down'
- `fdd298e5952bda51` : 'Answer the question to edit queued messages'
- `ea21c65daf87e2cb` : 'Enter a name for this view.'
- `171d2bd28d10fcc1` : 'A view with this name already exists.'
- `ae5217891f33d8de` : 'Agent access for 24h'
- `e2e8254c030c566c` : 'Hidden from agent'
- `85bc02790a389d5b` : 'Tried to check linked issues'
- `55b3d573e44ed675` : 'Tried to link pull requests'
- `bfb41b8d99a6f69d` : 'Unlinked pull requests'
- `3920d50c4926bb7f` : 'Tried to unlink pull requests'
- `9f42e4d4e7c6d292` : 'Checked linked pull requests'
- `4ea34a7a4ea1a5fe` : 'Tried to check linked pull requests'
- `d8c2d73904ed6464` : 'Started writing review guides'
- `acd1a8e32393a144` : 'Tried to start writing review guides'
- `6c49a7f003b216bf` : 'Found no failed checks to re-run'
- `5887433c45d03e78` : 'Thread copied'
- `f8dd92a3549f906f` : 'Failed to copy thread'
- `86dc00963b0c0848` : 'PR link copied'
- `b081c01918943e5b` : 'Failed to copy PR link'
- `671bbeb40c37e051` : 'Add dynamic workflows to mobile'
- `2e109cbe2e177777` : 'Quick question about the sidebar'
- `5a71c832489d5820` : 'Speed up the build cache'
- `01f591cca48d38b4` : 'Upgrade the editor to the new API'
- `10205cfa484b5416` : 'Find out why the sidebar jumps when the window is resized in split view'
- `df4fdf30955a7955` : 'Compacting before the cache expires…'
- `cd7b04b6cf312a8e` : 'Auto-compacted before cache expiry'
- `29996e99c60908c9` : 'Context compacted before sending'
- `b4dc01021faf4127` : 'Link this environment to T3 Connect for a public URL.'
- `c197c95f5ed66584` : 'Only this computer can call this address. Link T3 Connect for a public URL.'
- `656bc2938fa43ab7` : "Works wherever this environment's address is reachable, for example over Tailscale or your own proxy. Link T3 Connect for a public URL."
- `50bf2c8a1914d74d` : 'No longer registered on this server'
- `ff740b9a85183f7a` : 'Runs as part of other workflows'
- `3a22d6e521b377c5` : 'Started by hand'
- `fad02ca165bc267f` : 'Running its own steps'
- `8ba17ef39c0af4ea` : 'Ended early'
- `f2364cf2e915fb11` : 'Could not create the websocket authorization proof.'
- `fa218ed09d743bea` : 'Your cloud sign-in changed. Sign in again to authorize the environment.'
- `b333695edbedd54d` : 'Waiting for the T3 Connect sign-in to load.'
- `84d2e00915e85ac4` : 'Could not create the environment authorization proof.'
- `bb92b468263bf828` : 'Could not load the environment authorization key.'
- `10a08bee0ec77b65` : 'Timed out renewing the environment credential.'
- `061db4286660c980` : 'This device is offline'
- `7ada273df5553bca` : 'This device is still loading its T3 Connect sign-in'
- `1264a8595d7f54c0` : "This device's clock is off"
- `a74cb03733de05dd` : 'T3 Connect returned an error'
- `0e7c41f9168ff3d4` : 'This device could not prepare the connection'
- `232d79ff914c910d` : "T3 Connect did not accept this device's sign-in"
- `c987a6d0235cc6c4` : "This device can't reach T3 Connect"
- `b3fb340aca1c3cf1` : 'Connect this device to the internet. T3 Code reconnects on its own.'
- `6c121f1343c70355` : 'Wait a moment. T3 Code retries on its own.'
- `50aa3d832d08ed63` : 'If it keeps waiting, reload or restart T3 Code on this device.'
- `959db46811a67482` : 'Check that this device is signed in to the same T3 Connect account as the host.'
- `5aa542d96a0586e4` : 'Wait a minute. T3 Code retries on its own.'
- `da20a85d67fc4a71` : 'Wait a few minutes. T3 Code retries on its own.'
- `e3f82d69d5f4af68` : 'If it keeps failing, copy the diagnostics and report it.'
- `66be29976146fa46` : 'Restart T3 Code on this device.'
- `a300aff809415eee` : 'Sign out of T3 Connect and sign in again.'
- `e074b845dd506894` : "Check this device's internet connection."
- `886730f4461ac81a` : 'A VPN, firewall, or ad blocker on this device can block T3 Connect.'
- `78e71c35396e1200` : 'A VPN, firewall, or DNS filter on this device can block the tunnel.'
- `1a91e028fcc66d25` : 'Try another network, or add a direct route such as a Tailscale address.'
- `908211dc25baaa25` : 'Retry. If it keeps failing, copy the diagnostics.'
- `142615b813f083e3` : 'HTTP status'
- `5097e97ca9105f0b` : 'Attempts'
- `5f9328ee267bd6f3` : 'Next retry'
- `d9f6965d342cec70` : 'App version'
- `575601234743a0b1` : 'Host version'
- `6a7eefcdebd51956` : 'The environment credential is invalid.'
- `0a923bdf389555ac` : 'The environment credential does not grant the required access.'
- `b554ce38015db36b` : 'The environment rejected the authentication request.'
- `db50d2b507e02eee` : 'The environment endpoint could not be found.'
- `4ae4eca99dafb0dc` : 'This device is waiting for approval on the host.'
- `c168c9fffdde7ad8` : 'The environment could not authorize the connection.'
- `8abbb805af80b2a5` : 'The pairing details are invalid.'
- `9e0bfb0117e752dd` : 'The environment URL is invalid.'
- `78b74c9039fcde9a` : 'Only saved bearer environments can be edited.'
- `3aebd53b885b54da` : 'The saved bearer credential is unavailable.'
- `fc6c336587b4276a` : 'Waiting for approval on the host'
- `9dbe8b76006179c9` : 'Connection failed'
- `1519e7e4a83d00bb` : 'Failed to connect. Reconnecting...'
- `279a88b41264b2ee` : 'Pull request routing preferences are unavailable on this client.'
- `6321741d2a855181` : 'This environment does not have a saved connection endpoint.'
- `dbd54874f8c4c135` : 'The route order must list every saved route once.'
- `6c373bba6ca49e44` : 'No video received from the device. Reconnect to try again.'
- `e52ff92016010426` : 'Could not receive the device stream. Reconnect to try again.'
- `e742d2efbebae9a4` : 'Could not display the device stream. Reconnect to try again.'
- `73cfb218d47b7fb4` : 'Video decoder restarted.'
- `9689a1f05388dacc` : "This browser cannot play this device's WebRTC stream."
- `fb333d76045b519b` : 'This device is no longer available. Open it again to continue.'
- `a39d28427152ff07` : 'This Device Hub does not provide fixed Duo display feeds.'
- `f87190afbed03e8a` : 'Device stream stopped receiving video. Reconnecting…'
- `657347e47cac502f` : 'Video decoder fell behind. Reconnecting…'
- `3701c1824a7a9640` : 'Device stream stalled. Reconnecting…'
- `8c5e9c0debffcc50` : 'Device stream connection failed. Reconnecting…'
- `b0dca0cc483e966f` : 'Device stream found no network candidates yet. Retrying…'
- `4db44b94b0c2ae1c` : 'Device stream returned an invalid answer. Retrying…'
- `4097734a0f6ae3b6` : 'Switching to WebRTC.'
- `725e0b814b03df29` : 'Simulator input is unavailable'
- `4f334daae8d6f5fd` : "This browser cannot receive the device's WebRTC stream."
- `f1b60a28c714227b` : 'This browser cannot decode the Android stream (WebCodecs unavailable).'
- `65dacd78e64ee408` : "This browser cannot decode this device's stream (WebCodecs unavailable)."
- `d3136d981487784d` : 'Your DNS or firewall may be blocking T3 Connect. Try another network, such as a different Wi-Fi or mobile data.'
- `6fe2a1d2cdd2b639` : 'It may be overloaded, asleep, or off the network.'
- `ea08b989910e23f7` : 'Enter the full owner/repository name.'
- `b4fec19564e34b1e` : 'Provider status unavailable. Open Source Control settings and rescan.'
- `34edf13e0fbde802` : 'Enter a project path.'
- `4959f93cc44b0b17` : 'Windows-style paths are only supported on Windows environments.'
- `f1d1686e9329c118` : 'Relative paths require an active project in this environment.'
- `52e0f2acd8eefc92` : 'Attached image'
- `a9406cb603a18154` : 'Attached images'
- `ced6b5dc74e91b82` : 'Relay returned status for a different environment.'
- `283d4534fc9560c4` : 'Relay returned status for a different environment endpoint.'
- `5363258747067212` : 'Relay returned a descriptor for a different environment.'
- `324e032b346e5dd0` : 'DPoP URL is invalid.'
- `bebb7714dd6b1312` : 'Hint: Check that automatic date and time is enabled on both devices, then try again.'
- `a0d101eb315155fe` : 'Hint: Try again. If it still fails, clock skew may be the cause; check that automatic date and time is enabled on both devices.'
- `60cda93de4503e9b` : 'Hint: Try again. If the problem continues, copy the trace ID.'
- `4b158536bcdefb51` : 'Relay rejected the cloud session token.'
- `cf2d0f7908e7e145` : 'Relay rejected the DPoP proof.'
- `c0f95819f7b40c4a` : 'Relay rejected the authenticated request.'
- `d97bd3895f42af39` : 'Relay rejected an expired environment link proof.'
- `f1d9007e232392b0` : 'Relay has no active link for this environment. If it was deregistered from T3 Connect, link it again on that machine.'
- `8589743dd6d95593` : "The environment's T3 Connect tunnel is still being set up."
- `7ce2293d65777d54` : 'This environment is linked only to publish agent activity, so it cannot accept connections. On that computer, open Settings > Sharing & access and turn T3 Connect on.'
- `7862e9408c2e2094` : 'Relay rejected the environment connection request.'
- `7de1163e87f29054` : 'Relay timed out while contacting the environment endpoint.'
- `0711643f9d3fb731` : 'Relay rejected an expired agent activity publish proof.'
- `451052f59781a678` : 'Relay timed out before it finished the request (HTTP 504). Try again in a few minutes. If it keeps failing, copy the trace ID when you report it.'
- `9aaa21da01497d8d` : 'Offline for a while, so its T3 Connect tunnel was removed. Start T3 Code on that computer and update it to the latest version to reconnect.'
- `2047a3b7ca77f365` : 'Could not load relay DPoP proof key.'
- `9516251633488486` : 'Relay DPoP access token exchange timed out.'
- `1860144bdea16f13` : 'Relay environment listing timed out.'
- `0f01679cbd70c2eb` : 'Relay client device listing timed out.'
- `0337e93cb6c39f61` : 'Relay environment link challenge timed out.'
- `3632768b95354f46` : 'Relay environment linking timed out.'
- `7237ac10d727f112` : 'Relay environment unlinking timed out.'
- `6b66574410eb43ef` : 'Relay environment status request timed out.'
- `35ff303c3f0d69f5` : 'Relay environment connection timed out.'
- `8d57196a7854d2e7` : 'Relay mobile device registration timed out.'
- `fb761922741fe1c4` : 'Relay mobile device unregistration timed out.'
- `3f2f592f75954336` : 'Relay Live Activity registration timed out.'
- `0cf612f686bb2491` : 'Relay agent activity snapshot timed out.'
- `aac81e62cf8cd19b` : 'Relay T3 Chat link lookup timed out.'
- `fd16edb8e14be650` : 'Relay T3 Chat link request timed out.'
- `3757a7e7e6614061` : 'Relay T3 Chat unlinking timed out.'
- `3972e190f347696f` : 'Relay URL must be a secure absolute HTTPS origin.'
- `ea5ada135b0ccf17` : 'Could not exchange relay DPoP access token.'
- `737d3906ffff5cc6` : 'Could not exchange relay DPoP access token:'
- `db4b483af318c526` : 'Could not list relay-managed environments.'
- `d2b5993ea9857052` : 'Could not list relay-managed environments:'
- `8b9f85308d36e202` : 'Could not list relay client devices.'
- `d74be79bf76cf53f` : 'Could not list relay client devices:'
- `35461566f5b6cd17` : 'Could not create relay environment link challenge.'
- `b72837cc5bcc62ce` : 'Could not create relay environment link challenge:'
- `aef62d5995a9efb9` : 'Could not link relay environment.'
- `3dc555b1b7265a6b` : 'Could not link relay environment:'
- `dea79845757b440c` : 'Could not unlink relay environment.'
- `cf8e529baceed0b9` : 'Could not unlink relay environment:'
- `d11f4f2cd0f13fc3` : 'Could not get relay environment status.'
- `43a4f3d9d06615c9` : 'Could not get relay environment status:'
- `80b2d0995e0674a7` : 'Could not connect relay environment.'
- `8a24ec2ea7eeb8de` : 'Could not connect relay environment:'
- `ea43bceb3c7ca3df` : 'Could not register relay mobile device.'
- `4484635e6409b504` : 'Could not register relay mobile device:'
- `a69a73702723349c` : 'Could not unregister relay mobile device.'
- `a375aa781a25da80` : 'Could not unregister relay mobile device:'
- `0252b24c45880c93` : 'Could not register relay live activity.'
- `ec24a20f52d9a3a9` : 'Could not register relay live activity:'
- `3b970dd08cd01ad7` : 'Could not read relay agent activity snapshot.'
- `07e22f29bc10acdc` : 'Could not read relay agent activity snapshot:'
- `63e5559bcec057a3` : 'Could not read linked T3 Chat account.'
- `023665709a4a8cce` : 'Could not read linked T3 Chat account:'
- `95d4efeeb910db27` : 'Could not start T3 Chat linking.'
- `2a84feba2a5a0f50` : 'Could not start T3 Chat linking:'
- `2574c185a04794cc` : 'Could not unlink T3 Chat account.'
- `9aede2e3f482a399` : 'Could not unlink T3 Chat account:'
- `732a89aba392f0e2` : 'Relay granted unexpected DPoP access token scopes.'
- `5f452876d6f22e93` : 'Could not create relay token DPoP proof.'
- `5ccb5d6ac62fb4c4` : 'Could not create relay request DPoP proof.'
- `6901989f53524711` : 'Could not obtain the T3 Connect session token.'
- `33a1468c910c1c59` : 'Timed out obtaining the T3 Connect session token.'
- `8d8c6560ae7c6983` : 'The T3 Connect session token is unavailable.'
- `5dcd1920bf4390e5` : 'Sign in to T3 Connect before deregistering an environment.'
- `90eecee7de5a621f` : 'Sign in to T3 Connect before linking T3 Chat.'
- `165d0f587b040a74` : 'Sign in to T3 Connect before unlinking T3 Chat.'
- `4ab74e5b04bcbbdb` : 'Sign in to T3 Connect before loading relay data.'
- `f50c2c167df8c59e` : 'Could not load T3 Connect data.'
- `e64a058cde21bcdc` : 'Update the client and server to compatible versions.'
- `2682ac8c9cb59733` : 'Upload failed. Tap to retry.'
- `7a852a806bf97a90` : 'Could not reach that environment through T3 Connect with this account.'
- `2cab5cc58b8bf952` : 'Device tool versions have not been checked.'
- `805d4132c9755233` : 'Versions have not been checked. Reconnect the host and check versions.'
- `ee8f10f9673d9aa2` : 'Update pending. Required tools will install automatically when next used. The host needs network access; an older install is not used as a fallback.'
- `97ecf466ac79272d` : 'Required tools are installed automatically when needed. Checking versions does not install or start anything.'
- `6f99299bcc321604` : "This environment's T3 server chooses device tool versions for itself and its SSH hosts. Update that server to receive newer tool versions; updating only your browser or mobile app does not update a remote server."
- `eb6ece736b73c30b` : 'No DPoP signer is available to authorize the environment request.'
- `1cc3606699b32265` : 'Could not create the environment request authorization proof.'
- `b99d23b1147d1483` : 'No relay authorization service is available for the environment request.'
- `4e2c7d3a46bfc1a4` : 'Could not authorize the environment request.'
- `a38602a0ece3f34d` : 'The environment rejected the renewed session authorization.'
- `83297c79d5753217` : 'This environment is not connected.'
- `cdaf8495788f5c45` : 'Git action in progress.'
- `0b2a63f4f56a2294` : 'Git status is unavailable.'
- `1c62465168172651` : 'Sync branch'
- `3185100fcff5e9b5` : 'Commit is currently unavailable.'
- `208b09bf47d09af2` : 'Detached HEAD: checkout a branch before pushing.'
- `4c0ada2e443d6ec8` : 'Commit or stash local changes before pushing.'
- `2f6451d740159f3f` : 'Add an "origin" remote before pushing.'
- `ab6c5c4ec7614435` : 'Push is currently unavailable.'
- `bc98e8d56c68de29` : 'Commit & push to default branch?'
- `c6a62a801b7b9054` : 'Push to default branch?'
- `12ebc88b678d7a97` : 'Issues cannot be browsed for this host yet.'
- `bee6095ec0820dd2` : 'Not connected. Add your personal API key to list its issues.'
- `6c9e9697e0097edd` : 'Not connected. Add your API token to list its issues.'
- `15054a99a0bf2e22` : 'The saved credential was rejected.'
- `16fdda75ed209332` : 'The environment has no session.'
- `73697a9ce78c8797` : 'The source environment is not connected.'
- `a4737907fab5726a` : 'The folder for threads without a project has not reached this device yet. Try again.'
- `883dcb0264d65bf1` : 'Those threads and any archived threads are deleted from T3 Code. Provider sessions are kept.'
- `f8991a490732b907` : 'Any archived threads are deleted from T3 Code. Provider sessions are kept.'
- `bebcd316dae945d9` : 'This removes only the project entries, not the files on disk.'
- `35dbd4fa0d95b57e` : 'Other entries in this grouped project are unaffected.'
- `fc2ffe5f298d89fa` : 'This environment session is no longer valid (invalid_credential). Refresh the page or quit and reopen T3 Code.'
- `f35ed412353e4761` : 'The environment did not respond to the PR request.'
- `fbd8f6c6e68baa18` : 'The environment was removed.'
- `d08ccb18ce9f350f` : 'The environment HTTP connection is not ready.'
- `a21dc78925a16ea3` : 'The desktop app resumed without installing the prepared update.'
- `271334d88b8554f9` : 'Server update failed.'
- `bea831d808c58a30` : 'Server update failed:'
- `7d58eea9b7b3617b` : 'Could not synchronize environment data.'
- `0c09a0edd1762e4d` : 'Not reported'
- `cb0cedce492117a7` : 'Cached'
- `775c4a4f12684201` : 'Needs your input'
- `8961edb3139b2008` : 'background task'
- `d0a56145cb89b208` : 'Waiting on a subagent'
- `b20c254fc4f4c948` : 'Running a subagent'
- `70e182db5b885c48` : 'Waiting on a command'
- `fa2df246a03a7c18` : 'Running a command'
- `026237597d7cf82d` : 'Waiting on a monitor'
- ... et 3679 autres

</details>

<details><summary>Libellés mobile absents d'iOS : 1215</summary>

- `79dc52c991659484` : 'Choose a thread from the sidebar or start a new thread.'
- `7483448e11e2217a` : 'Select a workflow run'
- `b6f2c11f3498c3cd` : 'Choose a workflow run from the sidebar to inspect it.'
- `35325225704f953e` : 'Retry or remove the failed attachment'
- `3b7e9f240a52a34f` : 'This server does not support image uploads.'
- `e2255e49d1938b75` : 'This server does not support file attachments.'
- `646d46d0975c2a7b` : 'Could not paste images'
- `29a31520331dd309` : 'Some images could not be read.'
- `97275f1e88685cc7` : 'Could not attach pasted text'
- `6c268814a463830b` : 'Could not attach photo or video'
- `669bcd01847bdf30` : 'Could not open the photo library.'
- `4e711a1f314ce9de` : 'Could not open the file picker.'
- `ae8491fba28c9fc7` : 'Video attachments are unavailable here.'
- `ccebb91c05069165` : 'Could not import shared content.'
- `24d9cbd49d4a3685` : 'The connection dropped before this finished.'
- `78d84dfb70888176` : 'The environment request failed.'
- `f5367df81d216e89` : 'The request failed. Try again.'
- `34cdfb23f52ff218` : 'Choose a project first.'
- `a2a632e48a4cb54c` : 'This project is not loaded yet.'
- `8ad88d03b55218b9` : 'No model is available on this environment.'
- `adfbaeb670de7c00` : 'Drafts are kept in this session, but could not be saved on this device.'
- `fc1c573f44c6329b` : 'The thread could not be started.'
- `09c44e6aaef78c23` : 'The pull request could not be checked out.'
- `370aa14a5261f671` : 'The PR worktree has local changes and could not update to the PR head. Resolve them before trying again.'
- `bbc3826324ee9807` : 'A queued message cannot be left empty.'
- `38e12614234123c2` : 'It may have already started. Your edit is still in the composer.'
- `49413c094f376c9d` : 'This environment could not report usage.'
- `048e5d07e2ae001e` : 'Your transcription choice changed.'
- `a10ccb794f8ad2a5` : 'Install a transcription model for this environment in Settings → Voice, then try again.'
- `710b4429b8e77959` : 'You are offline'
- `2578105ff78ad9ec` : 'Cached data remains available. The preview will load when your connection returns.'
- `ee5f6b8da41888ad` : 'Cached data remains available. The review will load when your connection returns.'
- `a793f341a24b2f28` : 'Cached data remains available. The terminal will load when your connection returns.'
- `ceb6f5523f44212a` : 'The preview will load as soon as the environment is ready.'
- `202963f8f7fc9a31` : 'The review will load as soon as the environment is ready.'
- `4e478743842def88` : 'The terminal will load as soon as the environment is ready.'
- `6e3f9193be85bbba` : 'Reconnect the environment to load the preview.'
- `58eb132e69179c66` : 'Reconnect the environment to load the review.'
- `07c684feedd0abad` : 'Reconnect the environment to load the terminal.'
- `b41df0905d0e909e` : 'No session limit reported'
- `8860c743bf0b5088` : 'No weekly limit reported'
- `a603eec21fd47433` : 'Fit to screen'
- `04a8f57c0ec439e9` : 'Could not change this browser tab'
- `fd54c0a96a65b06e` : 'Could not close this browser tab'
- `bb53479ab88146fa` : 'Could not change the viewport'
- `02149a5e94cf92b9` : "This device can't open localhost pages"
- `91eb878d25ed1496` : 'Choosing files for a page is not available in this app yet.'
- `06862a1f626f2db3` : 'Could not send the files to the page'
- `51a23cd4d7f5e252` : 'Could not read the clipboard'
- `4ade356cf0d939f4` : 'Browser viewer could not start. Reconnect to try again.'
- `4e88f26ae597d49b` : 'Browser viewer stopped. Reconnect to try again.'
- `8fb40031cb85a684` : "This session can't open the browser stream. Reconnect to try again."
- `64ae3e89d0e2c944` : 'This tab was closed.'
- `4ab67f7efdaa0f68` : 'Browser stream failed.'
- `83deabb11b24d127` : 'Browser viewer could not load. Reconnect to try again.'
- `d3525873a1d4f72a` : 'New tab'
- `72291148e8383f9f` : 'Could not approve the device'
- `2d761e289538592f` : 'Could not deny the device'
- `f4482215b2e1d77f` : 'Request no longer waiting'
- `e6ba1e177afbaf94` : 'It expired or was answered elsewhere.'
- `52820fec157bb739` : 'The request is still waiting. Try again.'
- `a9e030bdffdd83ec` : 'A new device'
- `8fd035f7e9ab81f2` : 'Device viewer could not start. Reconnect to try again.'
- `cf52823935e4598e` : 'Device viewer stopped. Reconnect to try again.'
- `df0b8521871fc0bc` : 'Device viewer could not load. Reconnect to try again.'
- `0fa184e38ea1281b` : 'Device stream failed.'
- `87b847f038d7fdd3` : 'Preview not available here'
- `b2a7d77844630500` : 'Open it in Safari or share it to another app.'
- `25dc9ca4a6b85807` : "Couldn't show this file"
- `0e209a6a9b297a7d` : 'Preview limited to the first 1 MB of this file.'
- `d3fb0919525e849b` : 'This file contains binary data and cannot be shown as text.'
- `51b91978b22fe2c8` : 'Searching files…'
- `f4f273f98f62d092` : "Couldn't load files"
- `a4594ce1af1da600` : 'This folder has more entries than can be listed.'
- `421f8e0c86477b36` : 'Showing the first matches. Refine the search to narrow them.'
- `7fcd2323ff2d0db8` : 'It may be incomplete or damaged. Save the ZIP to open it in another app.'
- `c93f1b3dfbe58a92` : 'Too large to browse here'
- `68d280547b03eb64` : 'Reactions'
- `988b9a7158aeaf53` : 'No threads in this environment'
- `ab2bc227a65b87d3` : 'Choose another environment or create a new task.'
- `d9f2653c30769c69` : 'Create a task to start a new coding session.'
- `88f29e56d5447e8d` : 'Stopping...'
- `05c448e34ad034e3` : 'Could not delete pending task'
- `83a3930d77ed6c30` : 'The task is being sent.'
- `170a65c89426fe11` : 'Could not start thread'
- `ee0820e62d23424b` : 'Sends when its environment reconnects.'
- `3c857a9759c68dc6` : 'Regenerating…'
- `aaf8d3347f250eb2` : 'Could not delete thread'
- `285a81db1c306669` : 'Could not un-settle thread'
- `cd15620d82aebb2b` : 'The thread could not be archived.'
- `88bfd515a4849e8f` : 'The thread could not be deleted.'
- `aee4f63ebd0a7bc5` : 'The thread could not be settled.'
- `57e709214d46e57b` : 'The thread could not be un-settled.'
- `00fd39155f15d018` : "This environment's server does not support settling yet. Update the server to use Settle."
- `62665fcc9d0035d5` : 'Could not undo unpin'
- `462b43405ff77a6b` : 'Could not undo settle'
- `d1d4186f433d5161` : 'Could not restore snooze'
- `94a3b12ed12fc440` : 'The thread could not be snoozed.'
- `094a9abda77d1989` : 'Could not undo thread action'
- `638aecaf76618853` : 'Snooze for how many minutes?'
- `4072a86c49ce7fbd` : 'Snooze for how many hours?'
- `490eb6d7fb644963` : 'Snooze for how many days?'
- `10a01cf52ce48738` : 'Snooze for'
- `2fe165f267edbf80` : "This environment's server does not support snoozing yet. Update the server to use Snooze."
- `57496b93966ad0f7` : 'This thread is waiting on you. Respond to the pending request before snoozing it.'
- `1e7db752035af50b` : "This thread is still starting a turn. Try again once it's running."
- `69b2b255571329bf` : 'Could not wake thread'
- `15addf845885ce67` : "This environment's server does not support snoozing yet. Update the server to wake this thread."
- `62e60c21801387a4` : 'The thread could not be woken.'
- `f82afa7fcd46d6f0` : 'Could not pin thread'
- `9ade536105186bfc` : "This environment's server does not support pinning yet. Update the server to use Pin."
- `621572aad5273a78` : 'The thread could not be pinned.'
- `c677590697eb04bc` : 'Could not unpin thread'
- `3dbe265bc0385cb2` : 'The thread could not be unpinned.'
- `0e92865e18bc4a40` : 'Could not update auto-settle'
- `c773f8ffc9995bd7` : "This environment's server does not support turning auto-settle off per thread yet. Update the server to use it."
- `3a0028d38a615336` : 'The auto-settle setting could not be changed.'
- `576d1af7592d38b6` : "This environment's server does not support title regeneration yet. Update the server to regenerate thread titles."
- `c5f3c59f030f5efb` : 'The thread title could not be regenerated.'
- `7bbe0419bcc804fa` : 'Could not rename thread'
- `b96257e741d2d341` : 'Thread title cannot be empty.'
- `b6131c15e4f95d82` : 'The thread could not be renamed.'
- `34a59f5a86403a52` : 'Could not turn thread into a project'
- `81e765a9d8205e0d` : "This environment's server does not support reordering these threads. Update the server to arrange them."
- `3d7f0127e2fee356` : 'Saving…'
- `f014b8c4f111a8d0` : "Couldn't change labels"
- `bc34dd4771eb7472` : "Couldn't change assignees"
- `76a4114404a71d1e` : 'Someone'
- `129754340233135d` : "Update the environment's T3 Code server to browse issues."
- `ee07a37a7d4fa36f` : 'The next page failed.'
- `b41dac24853bef0c` : 'Involvement'
- `bc35c6ff2b81f3f4` : 'Sort'
- `e680f3baa388d993` : 'Search issues'
- `e3637d4c1e914b96` : 'Reconnect to make changes.'
- `2ea232f9a98b7594` : 'Toggle inspector'
- `674a06a6b0479a5a` : 'Toggle sidebar'
- `02158996aa76f7f1` : 'Searching…'
- `dad6d03305812b15` : 'This connection cannot switch branches.'
- `8efd8ed13f2c8ca8` : "Couldn't load branches"
- `7d57a302bcf7ca5d` : 'Switching…'
- `784b49560c5d717d` : 'No projects yet'
- `ff8f9123d05a95f9` : "Still reading the project's branches."
- `d7d9a6b08c864eaf` : 'Choose branch'
- `715bb3406a22f84d` : 'Each repository starts from its own default branch'
- `265adff271fa10c4` : 'Connect an environment in Settings to start a thread.'
- `428b15e099f9b590` : 'Choose a project to start a new thread.'
- `fa96493137f6517a` : "Could not update the environment's Live Activity preference."
- `80f2e896f90df81a` : 'The environment is not connected.'
- `9136892ded43caed` : 'Could not turn on agent activity publishing.'
- `f8df23da823ee450` : 'Could not obtain environment link proof.'
- `702ff6b513e4f343` : 'Relay returned credentials for a different environment.'
- `5cf4c79bd08492bb` : 'Relay returned credentials for a different endpoint provider.'
- `e2899c8054fbb173` : 'Could not configure environment relay access.'
- `69da2e5010a95425` : 'Agent work in progress'
- `8d3d8e56b406b05c` : 'Looking up…'
- `cb1112229fdd0e39` : 'Project added'
- `26f1c8878ff5e122` : 'Adding…'
- `d374555bd90eaa78` : 'Starting clone…'
- `f547f83be0bbe900` : 'Created without a first commit'
- `83415d81aad5dbb9` : 'Creating…'
- `b7dc7d87177ab427` : 'The project was created but has not reached this device yet. It will appear in the project list once the connection catches up.'
- `d3f64b38320167b5` : 'Project already exists'
- `45befddbe5a8053c` : 'Could not open link'
- `82527dc19c9b951d` : 'Drafts could not be loaded, so the prompt was not added.'
- `3a2e817f94fbcc10` : 'No connected environment offers threads without a project.'
- `99d14fc7983cfb3c` : 'Connect an environment first.'
- `5154426f23880dcf` : 'The prompt opens in a new task once the clone starts.'
- `3175535cfc53fc61` : 'Open the link again after the clone to get the prompt.'
- `d13800df043a1271` : 'Use without project'
- `685d0fc8abc6fe08` : 'Prompt from a link'
- `3b7381489ace8b65` : 'Linked prompt ready. Replace draft?'
- `40b65812be393a15` : 'Keep mine'
- `45b16a19c8aea76a` : 'This prompt had hidden characters, it may be malicious. They were removed. Read it before you send.'
- `d177d2651b64a130` : 'This prompt came from a link. Read it before you send.'
- `5e09174604d3bc96` : 'The requested model is not available, so your default is used.'
- `5570b96b724cb342` : 'Work on this in a thread'
- `49e373cc96067a82` : 'Loading linked threads…'
- `f4cb675704a7484e` : 'Reload the changes before adding line comments.'
- `f54278ce75bb9ab5` : 'Jump to file'
- `61ae015856b50086` : "Couldn't load changes"
- `f72966d8126a0630` : 'Branch changed · Reload to comment'
- `eefdd9873a20f627` : 'Tap a line to move the draft'
- `598116943e3fc97f` : "You can't reply to this discussion."
- `ef0b41af90e8f868` : 'Loading discussion'
- `49360e90b2c3fd8e` : 'Loading changed files'
- `ba911d207550f59d` : 'test files hidden'
- `08908de40cc47c2d` : 'Loading labels'
- `1a855e24dac40594` : 'Involvement'
- `c0c720add533e30c` : 'Updating…'
- `07f72dac46253206` : 'This environment can display stacks but cannot merge them.'
- `4933250bfa58a326` : 'Refresh the stack before merging.'
- `6b9d2b7e175ebfa0` : 'Checking stack membership…'
- `67fec35412208cff` : 'Checking stack…'
- `1b88033bee5a9d4e` : 'Submitting…'
- `bc7359ebbe28ba03` : 'The provider has more reviewers than it returned. Find additional reviewers on the provider.'
- `e1ef3b488504ac6e` : 'The provider has more reviewers than are listed here. Search to find them.'
- `8a23ffa6c47b6760` : 'More reviewers match than the provider returned. Keep typing to narrow it down.'
- `63a0b11525d6e945` : 'Tap someone to request a review. Tap a requested reviewer to remove the request. Changes are sent when you close this screen.'
- `0e7fe1e4a54ed827` : 'Loading reviewers'
- `1ce483a90af73eba` : 'Loading activity…'
- `78b926809086135f` : 'Deleting…'
- `1e849a5eb5bbdb8f` : 'Update branch'
- `479890264f91101c` : "Remove some context from this thread's draft, then try again."
- `293787b26fcef422` : 'Pending review · Tap to edit'
- `218e27e503f25235` : 'Reviews approved'
- `331f996f662b518c` : 'Awaiting review'
- `4bd5e84ea39b7c8b` : 'None assigned'
- `861dd46ff249853c` : 'Fast-forward merge'
- `f2ee07b8f2afa61f` : 'This environment connection is read-only.'
- `b96cead693434224` : 'This provider does not support merging here.'
- `7fc0162beda1b257` : 'Mark this draft ready for review before merging.'
- `9d31e7cd446b847f` : 'Resolve the branch conflicts before merging.'
- `c89d8c9ab933775f` : 'This repository has no available merge methods.'
- `205d0815dc742152` : 'Your review requested'
- `5b773c314d28d6ea` : "Couldn't load the stack."
- `e6c2068dcc559b96` : 'Reopen the closed layers before merging this stack.'
- `a73f75d3b7d5a956` : 'Mark every layer being merged ready for review.'
- `ac3738ed4aa2003c` : 'Refresh the stack to load its latest revisions before merging.'
- `181a346ebbedf4a6` : "Couldn't advance the list. Try again."
- `dc729a93802e996c` : 'This connection cannot read local diffs.'
- `7a7ce201c35ad042` : "Loading the thread's folder"
- `43acfa8e58d393a5` : 'No uncommitted changes'
- `73e8b461a9d43596` : 'Expand'
- `1adacc19d5be9bbf` : 'Unsupported format. Diff contents are not available.'
- `e2962d5b4c2f4d5d` : 'This file was renamed without modifications.'
- `f08d0c340f114844` : 'Old and new files have no newline at end of file.'
- `aa9a4fcd17ffd3c9` : 'New file has no newline at end of file.'
- `126fbad19fa72d64` : 'Old file has no newline at end of file.'
- `7e7a4e7ffc8d6526` : 'Diff too large to display. Tap to load it.'
- `fef84ac0cc0dd871` : 'Diff too large to display here.'
- `dc1b132c2317f2eb` : "Couldn't load this diff. Tap to try again."
- `f989a9f66f567019` : 'No text diff for this file.'
- `9928b8d47dd6995d` : 'Staged, unstaged, and untracked files'
- `bd8ff8a574e0730c` : 'Base branch unavailable'
- `4eeb60a196822842` : 'Non-text file'
- `d990a3001f66296a` : 'Diff preview is not available for this file format.'
- `ed784e2dac02f3b6` : 'Large diff'
- `d7925c561ef211a6` : 'Large diffs are not rendered by default.'
- `eeae993d86e0ba3b` : 'Load diff'
- `a4af3e331ce6b0f1` : 'Diff output hit the server size cap. Showing the available excerpt.'
- `28a1a0e55dfe76f7` : 'Diff was truncated before it could be parsed completely. Showing the raw excerpt.'
- `faeae1a4eb3f9ca2` : 'Unsupported diff format. Showing raw patch.'
- `75e52cedfdbdcedd` : 'Failed to parse patch. Showing raw patch.'
- `03964e427345c66f` : 'This preview exceeds the size limit. Changes shown are incomplete. Counts include all changes.'
- `c935146ed628e321` : 'This preview exceeds the size limit. Changes shown are incomplete.'
- `400a0f9306c4cf67` : 'Renderer'
- `f9ae912f12bead13` : 'JavaScript engine'
- `f642a2c310cf519a` : 'Cleared.'
- `cb3de01825167957` : 'Could not clear the cache.'
- `bb9c3e90a29d5145` : "This device caches each environment's thread list, opened threads and server config in the app cache directory so threads paint before they load. Clearing it keeps your environments, sign-ins and settings; the cache refills as you use the app. Android may also clear it when storage runs low."
- `d08ab04f7b784240` : 'Cached environments'
- `544ce45e6b104f54` : 'No environments are cached.'
- `4b2bd36b3e5f58d9` : 'Clear all cached data'
- `811c1bfb99017709` : "Tap again to clear every environment's cache"
- `d284f7d1d22fd454` : "This app's direct dependencies, bundled native libraries, and fonts. Select any package to read its license notice."
- `d9eefb80ec6ca9b2` : 'This license notice is unavailable.'
- `f1717c61ed32a017` : 'The page could not be loaded.'
- `c6b699978e3dfc11` : "Couldn't load the legal documents"
- `45ec6d84fb794278` : 'Paste or share the report into a GitHub issue. It contains the app version, the JavaScript error message, and the component stack. Error messages can quote values from the app, so read it over before sharing.'
- `6aadf8f63ee2f29a` : 'Share crash report'
- `99f461386ef60b26` : 'Preparing report…'
- `5fa7273019fa7f27` : 'Clear crash log'
- `0bb9ca714b49888b` : 'Tap again to clear startup crashes'
- `ce72ce4c1861d847` : 'Frame hitches'
- `c1dbf43fec2363f8` : "Records every frame that misses the display's refresh, with the list rows built during it. Keeps the screen at 120 Hz while on, so turn it off when done."
- `76a5f9b1743dffc2` : 'Record frame hitches'
- `28877d57def7066d` : 'Refresh report'
- `f7d8ba2f9ab16c15` : 'Copy report'
- `51152091b17b1cf2` : 'Connect to all your computers automatically.'
- `ee87bc51004c46d0` : 'Text preview'
- `af6e57d78920b33c` : 'Chat messages, headings, and prose scale with this size and typeface.'
- `8892e553d5365d77` : 'Themes'
- `f9881573052f2f43` : 'Floating navigation with a separate compose button.'
- `ca84d713416648b5` : 'Standard Android navigation bar and side rail.'
- `7ce1b1a6af4ca98c` : 'The thread could not be unarchived.'
- `9b65a664cac0ff3b` : 'Default config folder'
- `a68b246164e32833` : 'Name, e.g. Work'
- `d4dbd9a00b4fdd05` : 'More info'
- `55d3e5896e6959d2` : 'Available · Relay status unknown'
- `334e3eabe5154891` : 'This environment is no longer saved on this device.'
- `f162c234def3ab67` : 'Tried in this order. Add a route by pairing this environment again with a link from another network.'
- `40f2237f3d34185f` : 'Sign-in refused'
- `8970e5abf453eb43` : 'The desktop app on this machine closes and relaunches to update.'
- `b0178bf62f018fa3` : 'Tap again to update and restart. Running threads may be interrupted.'
- `56d3f4a265db57b9` : 'Refreshing…'
- `20fb17df3ae85930` : 'Tap + to add one.'
- `a0027242afc82925` : 'Agents send no feedback to the T3 team.'
- `1c3550ca6f3e631a` : 'Agents also report T3 Code problems they hit on their own.'
- `852caba091be79ab` : 'On a Mac, clone new worktrees from a checkout cached in the T3 home folder instead of writing every file. Uses Git’s normal checkout when it can’t. Turning it off deletes the cache.'
- `6bcab932555ed08c` : 'Reports go to the T3 team. A report you ask for is shown to you first in a card, with an outline of recent turns. Turn on Include the conversation there to add the messages of the turns the report is about.'
- `e16a9dad2a2b646f` : 'Connect an environment to try its betas.'
- `2e9a0d339c3466d9` : 'The bottom bar shows the first three enabled sections alongside Settings. Remaining sections appear at the top of Settings. Hidden sections appear only here. Settings always stays last. Saved on this device.'
- `c37bed0bc91263e4` : 'Ongoing activity unavailable'
- `6262bd719c6b7cbc` : 'Could not enable agent notifications.'
- `454f7656edd90f01` : 'Notification permission needed'
- `83ed1551f2c3d1be` : 'Enable notifications in system Settings to show ongoing agent activity.'
- `015efd07ad28c06c` : 'Some environments need an update'
- `fffee9da1a1944db` : 'The device preference was saved. Update older environment servers to apply the setting there.'
- `f37342ee0afd686a` : 'Ongoing activity enabled'
- `efdbea5c2d108c35` : 'Live Activities enabled'
- ... et 915 autres

</details>

Commandes de raccourcis absentes : `chat.citeSelection`, `thread.popout`, `thread.recent.next`, `thread.recent.previous`

Modèles absents : `antigravity/gemini-3.8-flash`, `antigravity/gemini-3.8-flash-high`, `antigravity/gemini-3.8-flash-low`, `antigravity/gemini-3.8-flash-medium`, `antigravity/gemini-4-argon`, `antigravity/gemini-4-carbon`, `codex/gpt-6-astra`, `codex/gpt-6.1-sol`, `codex/gpt-daybreak-blue-latest`

_Méthode : comparaison de chaînes et d'identifiants, sans IA. Un libellé trouvé ne prouve pas le comportement : le registre `docs-spec/parity/*.tsv` reste la référence. Généré par `scripts/t3-watch/t3watch.py`._
