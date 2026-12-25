# Background dictation: real device protocol (#19)

Spec: `docs/specs/2026-12-21-background-dictation.md`. Owner decision: iOS 27 only, no iOS 18 run.
Record every run on video (screen recording plus a second camera for calls and the Lock Screen).

## Already proven on the simulator

- A take killed while recording (manifest left `recording`, audio on disk) is sealed at launch,
  transcribed with no tap (Apple on device when no Mac), and its text is written to the journal with
  its audio kept (state `transcribed`). After another kill it shows as "1 dictation ready to add".
- A dictation Live Activity this process does not drive ends at launch (no running clock left).
- The Live Activity renders in the Dynamic Island (red dot and clock). Debug hook:
  `defaults write com.ultra.fondation.mobile FONDATION_DICTATION_DEMO starting|recording|paused|stopped|killed`
  (`killed` is a recording with no more news from the app: its end must show after about 20 seconds).
- Unit tests: `FondationSpeechTests/DictationBackgroundTests`, `DictationTimestampsTests`, `DictationRecorderTests`,
  `DictationPauseTests`, `DictationEarlyStopTests`, `FondationWidgetCoreTests/FondationDictationActivityTests`,
  `FondationMobileTests/DictationBackgroundAppTests`, `DictationReturnTests`, `DictationEndReasonTests`.

## Needs the real iPhone (iOS 27)

1. 10 minutes across 3 apps, screen locked in the middle: the full transcript matches a read script.
2. Incoming call accepted, then ended: visible pause, then recording resumes by itself when iOS
   recommends it; if iOS does not, "Paused. Tap Resume" and Resume from the Live Activity works while
   another app is in front (`AudioRecordingIntent`).
3. Siri mid-take: same as 2.
4. Kill from Xcode mid-take: relaunch transcribes the take automatically; the old Live Activity ends.
5. Stop from the Lock Screen without unlocking: the text reaches the draft (background task after Stop).
6. Kill after Stop, before opening the draft: the text is in Saved dictations at relaunch.
7. Pause for 10 minutes with another app in front: the take ends by itself, saved, and the microphone
   indicator goes away. The Live Activity says "Recording stopped" and why (or "Transcribes when you
   open Fondation" if iOS suspended the app), and the app says why at the return.
8. During a take, start picture in picture and read aloud: both are refused with a reason, the
   recording goes on.
9. End a take in a thread, tap "Make issues": the thread gets the transcript with `[mm:ss]` markers
   and the agent answers with issue drafts first. The draft text has no markers.
10. Dictate in an existing chat, spend more than 10 minutes in other apps, then come back: once with
    the app icon, once with a tap on the Live Activity. Both times the same chat is on screen with its
    recording bar, and its text matches the read script. Repeat on an iPad.
11. Kill from Xcode mid-take with another app in front, and do not relaunch: within 30 seconds the
    Lock Screen and the Dynamic Island say "Recording stopped", with no clock and no buttons. Same run
    during a pause: "Paused" stays until the 10 minutes are over, then "Recording stopped".
12. A refused Resume: call or Siri mid-take, then Resume from the Lock Screen while the call or Siri still has
    the microphone. The take stays "Paused" with "Microphone unavailable. Tap Resume", and never ends by itself
    before the 10 minutes. Resume again once the call is over: the recording goes on.
13. Pause from the Lock Screen with another app in front, then Resume: once after 9 minutes 50, once just
    after 10 minutes, before the end of the take is said. The recording goes on both times.
14. Apple on this device with no Mac, 12 minutes with another app in front, screen locked for some of them: the
    Lock Screen and the Dynamic Island never say "Recording stopped" before Stop, and the text matches the read
    script up to its last sentence. "live stopped at" in the diagnostics (`dictation.diagnostics`) tells that
    Apple stopped early.
