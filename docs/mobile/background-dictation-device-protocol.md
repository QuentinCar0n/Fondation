# Background dictation: real device protocol (#19)

Spec: `docs/specs/2026-12-21-background-dictation.md`. Owner decision: iOS 27 only, no iOS 18 run.
Record every run on video (screen recording plus a second camera for calls and the Lock Screen).

## Already proven on the simulator

- A take killed while recording (manifest left `recording`, audio on disk) is sealed at launch,
  transcribed with no tap (Apple on device when no Mac), and its text is written to the journal with
  its audio kept (state `transcribed`). After another kill it shows as "1 dictation ready to add".
- A dictation Live Activity this process does not drive ends at launch (no running clock left).
- The Live Activity renders in the Dynamic Island (red dot and clock). Debug hook:
  `defaults write com.ultra.fondation.mobile FONDATION_DICTATION_DEMO recording|paused`.
- Unit tests: `FondationSpeechTests/DictationBackgroundTests`, `DictationTimestampsTests`,
  `FondationMobileTests/DictationBackgroundAppTests`.

## Needs the real iPhone (iOS 27)

1. 10 minutes across 3 apps, screen locked in the middle: the full transcript matches a read script.
2. Incoming call accepted, then ended: visible pause, then recording resumes by itself when iOS
   recommends it; if iOS does not, "Paused. Tap Resume" and Resume from the Live Activity works while
   another app is in front (`AudioRecordingIntent`).
3. Siri mid-take: same as 2.
4. Kill from Xcode mid-take: relaunch transcribes the take automatically; the old Live Activity ends.
5. Stop from the Lock Screen without unlocking: the text reaches the draft (background task after Stop).
6. Kill after Stop, before opening the draft: the text is in Saved dictations at relaunch.
7. Pause for 10 minutes: the take ends by itself, saved, and the microphone indicator goes away.
8. During a take, start picture in picture and read aloud: both are refused with a reason, the
   recording goes on.
9. End a take in a thread, tap "Make issues": the thread gets the transcript with `[mm:ss]` markers
   and the agent answers with issue drafts first. The draft text has no markers.
