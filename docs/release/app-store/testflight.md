# TestFlight texts (draft)

## What to Test (build 0.2.0 (20099))

Welcome to the first public build of Fondation for iPhone and iPad.

You need the Fondation Mac app (github.com/QuentinCar0n/Fondation/releases) with Claude Code or
Codex installed and signed in on that Mac.

Please try:
1. Pairing: on the Mac, Settings > About > Mobile app, then scan the QR code with the phone.
2. Start a thread on the Mac and follow it on the phone: streaming answer, diff, files.
3. Approvals: when the agent asks for permission, approve or deny from the phone, also from a
   notification.
4. Several accounts: add a second Claude or Codex account on the Mac and pick it for a new thread.
5. Bots: create a bot, run it, then use Stop all.
6. Usage: open Usage and check the limits match what the agent reports.
7. Jumpspace: allow remote control on the Mac, then open your Mac screen from the phone or iPad.
8. Leave the network (cellular) with Fondation Connect signed in: the thread should keep updating.

Tell us about anything that looks broken, slow or confusing: use the TestFlight feedback
(screenshot + comment), or open an issue on GitHub.

## Beta App Review information

| Field | Value |
| --- | --- |
| Contact | the account holder's name, e-mail and phone (fill in) |
| Sign-in required | No. The app works without an account on the local network; the Fondation account is optional (Fondation Connect). |
| Demo account | Not needed. If review asks for one, create a Fondation account with an e-mail you control and give the e-mail; sign-in is by e-mail link, so also provide the 8-digit code flow instructions. |

Review notes (paste as is):

> Fondation is a companion app for a desktop app that runs AI coding agents (Claude Code, Codex)
> on the user's Mac. The iPhone and iPad app pairs with the Mac by scanning a QR code shown by
> the Mac app, then shows the agents' threads and lets the user answer questions and approve
> actions. Without a paired Mac, the app shows its pairing screen.
>
> Permissions: camera scans the pairing QR code; local network reaches the Mac; microphone and
> speech recognition are for dictation in the composer; Face ID confirms the user before a
> remote connection; photos attach images to a message. Health, Location, Contacts, Calendars,
> Reminders and Finance are optional read-only "connectors" that the user turns on one by one to
> let their own agents read that data on request; nothing is read until the user turns a
> connector on and approves each read. HealthKit data is never sent to us, never used for
> advertising, and only goes to the user's own Mac.
>
> Background modes: audio keeps Picture in Picture of the Mac screen running; background fetch
> refreshes thread notifications.
