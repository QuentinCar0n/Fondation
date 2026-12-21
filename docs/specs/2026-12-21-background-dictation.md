# Background dictation via Live Activity (#19) (2026-12-21)

Owner request: "Start a dictation in Fondation, swipe up to the iPhone Home Screen or open
another app, and keep talking with 100% confidence that everything is recorded." Main use:
test an app live while describing out loud what goes wrong, then turn that feedback into
issues. This page audits the path from leaving the app to coming back and lists the fixes.
Design only: no product code in this change.

Paths are under `apple/` unless they start with `crates/` or `docs/`.

## 1. Current behavior

### Recording

- `MobileDictation` (`Apps/FondationMobile/Sources/MobileComposerViews.swift:701`) starts a
  `DictationSession` (`Packages/FondationKit/Sources/FondationSpeech/DictationSession.swift:64`,
  phases `idle`, `preparing`, `recording`, `finishing`).
- Capture is `AVAudioEngine` with an input tap (`DictationRecorder.swift:55`, :117). Session:
  `.playAndRecord`, mode `.spokenAudio`, `[.duckOthers, .allowBluetoothHFP, .defaultToSpeaker]`,
  then `setActive(true)` (`DictationRecorder.swift:89-90`).
- A watchdog restarts the engine after 1.2 s without a buffer, 3 times, then reports an
  interruption (`DictationRecorder.swift:76`, :129-164).
- Background: `UIBackgroundModes` = `audio`, `fetch` (`Apps/FondationMobile/InfoExtra.plist:52-56`).
  Dictation ignores `scenePhase`; it relies on the audio mode alone.

### Audio journal (#18)

- `Application Support/Dictations/<uuid>/`: `manifest.json` (state `recording|stopped|failed`,
  attempts, origin) and `part-NNNN.pcm` (16 kHz mono Int16), a new part every 10 s
  (`DictationJournal.swift:5-54`, :130-185). Every tap buffer is appended on a serial queue.
- `audioSurvivesAKillMidRecording` (`Packages/FondationKit/Tests/FondationSpeechTests/DictationSessionTakesTests.swift:234`)
  covers the kill case at session level.

### Transcription

- Live during recording: `SpeechAnalyzer` + `SpeechTranscriber` on iOS 26+, else
  `SFSpeechRecognizer` restarted past its ~1 min task limit (`AppleSpeech.swift:231`, :359,
  :425-427). Server engines (Mac Whisper, cloud) get chunks of 6 to 24 s cut on silence while
  the user speaks (`AudioChunker.swift:39`, `DictationSession.swift:296-365`).
- After Stop, `stop` waits up to 20 s for the transcript, then falls back to Apple live text
  (`DictationSession.swift:370-401`).

### Live Activity

- `FondationDictationAttributes` with `status`, `startedAt`, `level`, `segments`, `message`
  (`Packages/FondationKit/Sources/FondationWidgetCore/FondationDictationActivity.swift:24-42`).
  Elapsed time is drawn by `Text(timerInterval:)`, not pushed.
- Widget: `Apps/FondationMobile/Widgets/FondationDictationLiveActivity.swift:10` (lock screen
  :111, Dynamic Island :17-43). Pause / Resume / Stop are `LiveActivityIntent`s
  (`Apps/FondationMobile/Shared/FondationDictationIntents.swift:8,17,26`) that call
  `FondationDictationBridge.handler`.
- `MSDictationLive` (`Apps/FondationMobile/Sources/MobileDictationLive.swift:19`) drives it with
  a 400 ms `tick()` (:52-79); level updates at most once per second (:110-112).

### Interruptions

- `interruptionNotification`: began sets paused, ended calls `setActive(true)` and reinstalls
  the tap, else shows "Tap to resume recording" (`DictationRecorder.swift:174-193`). Route
  change and media services reset restart the engine (:195-201).

### Gaps found

| # | Gap | Where | Effect |
| --- | --- | --- | --- |
| G1 | Stop deactivates the audio session before transcription ends; no `beginBackgroundTask` | `DictationRecorder.swift:244`, `DictationSession.swift:392-401` | Stopped from the Live Activity while in another app, the app can be suspended mid-transcription. Text stalls. |
| G2 | Final text is held only in memory, and the journal audio is removed before `onText` | `DictationSession.swift:439`, :450; `MobileSettingsGlobalVoice.swift:46-65` | Killed after transcription but before the draft is opened: text and audio both lost. Breaks "nothing lost". |
| G3 | `deliver` drops text when `ownerKey` is nil | `MobileSettingsGlobalVoice.swift:47` | Silent loss. |
| G4 | Live Activity buttons do nothing on a cold launch: `handler` is set by a SwiftUI `.task` | `FondationDictationIntents.swift`, `MobileDictationLive.swift:40-49`, :217 | "Stop from the Live Activity" fails after a relaunch. |
| G5 | Orphan Live Activity after a kill keeps a running clock | `MobileDictationLive.swift:28`, :119-127 | Lies about recording. |
| G6 | `fondation://dictation` is not routed | `Widgets/FondationDictationLiveActivity.swift:15`, :46; `MobileWidgetPublisher.swift:136-155` | Tap opens the app but not the draft. |
| G7 | Interruption end ignores `.shouldResume`; no iOS 27 life-cycle notifications | `DictationRecorder.swift:174-193` | Resume attempts when iOS says no; stuck states when no end event arrives. |
| G8 | Other features change the shared `AVAudioSession` category with no dictation check | `MobileScreensPiP.swift:34`, `MobileSettingsVoice.swift:518`, `MobileSettingsSwipeActions.swift:233-258` | PiP or read-aloud during a dictation switches to `.playback`; recording stops. |
| G9 | Takes killed in `.recording` or left `.stopped` are never transcribed automatically | `MobileDictationLive.swift:172-175` | User must find the Review banner. |
| G10 | Up to 10 s of the current part not synced to disk | `DictationJournal.swift:130-158` | Only on power loss or OS crash; a killed app keeps it. |
| G11 | No app-level, device or E2E test of background, kill, Live Activity | `Apps/FondationMobile/UnitTests`, `scripts/e2e-user/scenarios` | No proof for the acceptance criteria. |

## 2. Platform limits (Apple documentation, checked 2026-12-20)

- **Keep recording in background: allowed.** With the `audio` background mode, an app whose
  record session is active keeps running when it goes to the background or the screen locks
  ([Configuring background execution modes](https://developer.apple.com/documentation/xcode/configuring-background-execution-modes)).
  The orange microphone indicator shows. Today's setup already does this.
- **Start recording from background: not allowed**, except through an
  [`AudioRecordingIntent`](https://developer.apple.com/documentation/appintents/audiorecordingintent)
  (iOS 18.0+, our deployment target is 18.0, `Apps/FondationMobile/project.yml:4-5`). Apple:
  "you must start a Live Activity when you begin the audio recording and keep it active as long
  as you record audio. If you don't start a Live Activity, the audio recording stops." So
  Resume after a pause while in another app needs the resume intent to conform to
  `AudioRecordingIntent`, and the Live Activity must stay up for the whole take.
- **Live Activity buttons**: [`LiveActivityIntent`](https://developer.apple.com/documentation/appintents/liveactivityintent)
  (iOS 17+). "The system launches your app process without opening the app, performs the
  intent". So the intent must work with no SwiftUI scene (G4).
- **Live Activity lifetime**: active up to 8 hours, then removed from the Dynamic Island and
  kept on the Lock Screen up to 4 more hours. Static plus dynamic data max 4 KB
  ([Displaying live data with Live Activities](https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities)).
  A 10 to 60 minute take is far below the limit. Local updates from a running app are not
  push-budgeted, but the system can coalesce frequent updates; 1 Hz level is the ceiling we
  should keep. `NSSupportsLiveActivitiesFrequentUpdates` concerns push updates, not needed.
- **Interruptions**: phone call and Siri deactivate the session. iOS 27 adds life-cycle
  notifications (`didBecomeActiveNotification`, `didBecomeInactiveNotification`,
  `resumptionRecommendationNotification`) that "don't get out of sync when the system can't
  deliver an end event"; `interruptionNotification` is deprecated there
  ([Handling audio interruptions](https://developer.apple.com/documentation/avfaudio/handling-audio-interruptions)).
  Reactivating a record session from background after an interruption is not guaranteed; if
  refused, the take must end visibly with the audio kept.
- **Speech**: `SpeechAnalyzer` runs on audio sequences of any length; we run it in-process,
  so it lives as long as the process does. Not confirmed from Apple docs: whether on-device
  recognition is throttled in background. The journal makes this harmless: the audio is the
  source of truth, text can be redone.
- **Kill**: iOS can terminate a background app under memory pressure, audio mode or not.
  Nothing restarts recording after that. The promise is "audio up to the kill is kept and
  transcribed", not "recording survives a kill".

## 3. Proposed design

Principle: **the journal is the source of truth from the first buffer to the moment the text
is in a saved draft.** Nothing is deleted before the text is persisted.

1. **Persist the text before deleting the audio (G2, G3).** Write `transcript.txt` (final
   text, engine, origin key) into the take's journal folder, then deliver, then delete the
   folder only when the draft store has saved the text (draft persistence already exists per
   thread; delivery acknowledges with the draft revision). No origin: keep the take in the
   saved list with its text, copy to clipboard, and show it in the Review sheet.
2. **Keep the process alive after Stop (G1).** Wrap `finishing` and recovery in
   `UIApplication.beginBackgroundTask` (about 30 s). Keep the audio session active until the
   transcript is final, then deactivate. If time runs out, the take stays `stopped` with its
   audio; the Live Activity shows "Saved, transcribing when you open Fondation".
3. **Cold-launch intents (G4).** Move `FondationDictationBridge.handler` setup to
   `application(_:didFinishLaunchingWithOptions:)` (app delegate), not a SwiftUI `.task`.
   Stop on a cold process with no live session: mark the newest `recording` take `stopped`,
   end the activity as "Saved". Make `DictationResumeIntent` (and a new "Start dictation"
   intent used by #3) conform to `AudioRecordingIntent`.
4. **Orphan activities (G5).** At launch, end every `Activity<FondationDictationAttributes>`
   that has no live session, with final state `saved` and the take's real duration.
5. **Route the tap (G6).** Handle `fondation://dictation[?take=<id>]`: open the origin draft
   and scroll to the "Transcribing" status, or the Review sheet for orphan takes.
6. **Interruptions (G7).** Honor `.shouldResume`: resume only when set, else stay paused
   with "Paused. Tap Resume" in the app and Live Activity (Resume is an
   `AudioRecordingIntent`, so it works from the Live Activity in another app). On iOS 27 use
   the life-cycle notifications; keep the legacy observer below 27. Each pause starts a new
   journal part so the timeline stays honest. After 10 minutes paused, end the take as
   "Saved" so the mic indicator does not linger.
7. **One owner of the audio session (G8).** A small `AudioSessionArbiter` in FondationKit:
   dictation holds a lease; PiP, read-aloud and the swipe-action recorder ask the arbiter and
   are refused (with a visible reason) while a lease exists.
8. **Automatic recovery (G9).** At launch and when the Mac reconnects, transcribe every
   `recording` or `stopped` take with audio, inside a background task, with a visible
   "Transcribing recovered dictation" pill on its draft.
9. **Durability (G10).** `fsync` the current part every 2 s (cost: one sync per 64 KB, fine).
10. **Feedback to issues.** At the end of a take, the draft gets a "Make issues" action:
    it sends the transcript to a chosen thread (default: last thread of the same project) with
    a fixed prompt "Turn this spoken test feedback into GitHub issues, one per problem". No new
    daemon API: it is a normal message. Recording timestamps are kept as `[mm:ss]` markers
    every 30 s so the agent can quote moments.

## 4. Alternatives

| Option | For | Against |
| --- | --- | --- |
| A. Harden the current in-process path (this spec) | Small diff, uses what exists, works on iOS 18 | Still loses the tail after a kill (by design, audio kept) |
| B. `AVAudioRecorder` to an `.m4a` file instead of engine + PCM parts | Apple-managed file, fewer moving parts | No live level/transcript from the same tap without a second engine; file may be unreadable after a kill (moov atom) |
| C. Push-to-talk framework (`PTChannelManager`) | System UI for talk sessions | Built for walkie-talkie; wrong model, App Review risk |
| D. Record on the Mac via Continuity | Mac never suspended | Needs Mac nearby, laggy, not the use case |

Recommendation: **A**. B is worse for kill recovery than raw PCM parts.

## 5. Data model and API changes

- Journal folder: add `transcript.txt` and manifest fields `transcribedAt`, `deliveredAt`,
  `draftRevision`, `pausedAt[]`. State gains `transcribed`. Old manifests decode with defaults.
- `FondationDictationAttributes.ContentState`: add `pausedSeconds` (to freeze the clock while
  paused, via `Text(timerInterval:pauseTime:)`), `takeId`. Stays far below 4 KB.
- New intent `StartDictationIntent: AudioRecordingIntent` (shared with #3).
- No daemon or protocol change.

## 6. Migration

None for users. Takes already on disk keep working: missing fields default, recovery treats
`recording` as `stopped`.

## 7. Risks

- `AudioRecordingIntent` behavior on iOS 18 vs 26/27 differs in details; verify on a real
  device of each major version available.
- Keeping the session active during `finishing` delays other apps' audio by up to 20 s.
- Background task expiry still can cut a long server transcription; mitigated by item 2 state.
- The arbiter may surprise users who start PiP mid-dictation; the refusal must say why.

## 8. Test plan

- Unit (FondationSpeech): journal keeps audio until `deliveredAt`; `transcript.txt` written
  before `onText`; kill between transcription and delivery recovers the text; `.shouldResume`
  false stays paused; pause starts a new part; arbiter refuses `.playback` during a lease.
- App unit: intents with no scene (handler set in app delegate); orphan activity cleanup;
  `fondation://dictation` routing.
- E2E scenario `scripts/e2e-user/scenarios/DICT-BG1.yaml` on the `iPhone` simulator: start,
  background via Home, wait 60 s, Stop through the Live Activity intent, reopen, assert text.
  (Simulators cannot test calls or Siri.)
- Real device protocol (written in `docs/` with the implementation), recorded on video:
  1. 10 minutes across 3 apps, screen lock in the middle, full transcript matches a script.
  2. Incoming call accepted, then ended: visible pause, Resume from the Live Activity.
  3. Siri mid-take.
  4. Kill from the debugger mid-take: relaunch recovers and transcribes automatically.
  5. Stop from the Lock Screen without unlocking.
  6. Kill after Stop before opening the draft: text present at relaunch.

## 9. Open questions for the owner

1. After a call or Siri, should recording **resume automatically** when iOS allows it, or
   always wait for a tap on Resume?
2. Maximum pause before the take ends by itself: 10 minutes OK?
3. "Make issues": which thread by default (last thread of the project, a dedicated "Feedback"
   thread, or ask each time)? Should it create the GitHub issues directly or show drafts first?
4. Should PiP and read-aloud be **refused** during a dictation (proposed), or should dictation
   stop when they start?
5. Keep the `[mm:ss]` timestamps in the draft text, or only in the copy sent to "Make issues"?
6. Is a real-device test on iOS 18 still required, or only the current iOS major?

## 10. Owner decisions (2026-12-21)

1. Resume automatically after a call or Siri when iOS allows it.
2. Auto end after 10 minutes of pause.
3. "Make issues" targets the current thread and shows drafts first.
4. Dictation wins: PiP and read aloud do not interrupt a dictation.
5. `[mm:ss]` markers only in the copy sent to "Make issues", not in the draft.
6. No iOS 18 device test; iOS 27 only.
