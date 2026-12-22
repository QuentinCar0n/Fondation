# App Privacy answers (draft)

For App Store Connect > App record > App Privacy. Based on the code of 0.2.0, the privacy
manifest (`apple/Apps/FondationMobile/Sources/PrivacyInfo.xcprivacy`), `docs/help/privacy.md`
and `docs/release/crash-reports.md`. Review before publishing: you answer for the whole app.

Apple's definition: data is "collected" when it leaves the device in a way that you (the
developer) or your partners can access. Data the phone sends to the user's own Mac, directly or
through the end-to-end encrypted Fondation Connect relay, is not collected: neither you nor the
relay can read it.

## Do you or your third-party partners collect data from this app?

Yes.

## Data types

| Category > type | Collected | Linked to the user | Tracking | Purposes | Why |
| --- | --- | --- | --- | --- | --- |
| Contact Info > Email Address | Yes | Yes | No | App Functionality | Fondation account (sign-in by e-mail link, Sign in with Apple, GitHub). Only when the user signs in. |
| Identifiers > User ID | Yes | Yes | No | App Functionality | Account id and the list of linked devices on the account service. |
| Diagnostics > Crash Data | Yes | No | No | App Functionality | Only when the user turns on "Help improve Fondation" (off by default); redacted MetricKit reports. |
| Diagnostics > Performance Data | Yes | No | No | App Functionality | Same switch: hang and resource reports. |

Everything else: **not collected**. In particular:

- Health, Location, Contacts, Calendars, Reminders, Financial Info, Photos: read on the device
  only when the user turns on a connector, and sent only to the user's own Mac. Not collected.
- User Content (prompts, answers, code, files, screenshots of the Mac): stays between the user's
  devices. Not collected.
- Central memory (facts the user or the agents keep, shown on the iPhone's Memory page): stored
  on the user's Mac, sent only to the user's own agents (Claude Code, Codex) under the user's
  account, and to the user's own backup repository encrypted. Not collected. The memory model is
  downloaded by the Mac from Hugging Face, never by the iPhone.
- Usage Data, Analytics, Advertising Data: none. Fondation sends no analytics.
- Device ID: none. Push notification tokens are stored by the account service to deliver the
  user's own notifications; Apple does not count them as a device identifier for tracking.

## Tracking

No. The app does not track users across apps or websites and has no advertising SDK
(`NSPrivacyTracking` is false, no tracking domains).

## Follow-ups

- Add Crash Data and Performance Data (not linked, App Functionality) to
  `NSPrivacyCollectedDataTypes` in `Sources/PrivacyInfo.xcprivacy`, so the manifest matches
  these answers. Not changed tonight (app source owned by another work stream).
- The coding agents themselves (Claude Code, Codex) run on the Mac and send prompts and code to
  their provider under the user's own account. That flow is outside the iOS app; it is described
  in the privacy policy.
