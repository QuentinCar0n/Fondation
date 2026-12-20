# Trusted devices with Face ID: manual proof checklist

Date: 2026-12-17. For the maintainer, on a real iPhone (the simulator has no Secure Enclave and no Connect tunnel to a real Mac).

Spec: `docs/superpowers/specs/2026-12-17-trusted-device-biometric-design.md`, section 5. Plan: `docs/superpowers/plans/2026-12-17-trusted-device-biometric.md`.

## Before you start

- The Mac runs a daemon built from `feat/bots` at or after the Task 4 commit, and it is linked to Fondation Connect.
- The iPhone runs the app from the same commit, signed in to the same account, with Face ID set up.
- On the Mac, open Settings, then Devices, then Remote desktop. Note the device list. The subtitle reads "Paired devices connect after Face ID or Touch ID on the device."
- The "Require approval for new devices" toggle is no longer shown, in Devices or in Fondation Connect.
- Keep the daemon log open (`~/Library/Logs/Fondation/fondationd.log`, or the path your install uses). Look for `presence_registered`, `presence_verified` and `presence_rejected`. No key, nonce or signature may appear in it.

## 1. Over the LAN (direct Connect link)

- [ ] iPhone and Mac on the same Wi-Fi. Open the Mac from the iPhone through Fondation Connect, then open Remote desktop.
- [ ] Face ID appears once, with "Connect to <Mac name>".
- [ ] The Mac screen shows within a few seconds. No toast, panel, notification or banner on the Mac. Only the menu bar indicator with "Stop all".
- [ ] Daemon log: at the first connection, `presence_registered`, then `presence_verified`. Later connections show only `presence_verified`.
- [ ] Mac Settings: the iPhone appears in the device list with "Connects without asking".

## 2. Over the relay

- [ ] Turn off Wi-Fi on the iPhone (cellular only), or use another network. Open Remote desktop again.
- [ ] Face ID once, then the screen goes live, with no alert on the Mac.

## 3. Face ID canceled

- [ ] Close Remote desktop. Open it again and tap Cancel on the Face ID sheet.
- [ ] The iPhone shows "Not connected", the message "Face ID was canceled. Nothing was sent to the Mac.", and the buttons Close and Try again.
- [ ] Nothing at all shows on the Mac: no request, no notification, no session in Settings.
- [ ] Daemon log: no `presence_rejected` and no stream for that attempt (only a challenge was issued).
- [ ] Try again asks for Face ID again. Succeeding goes live.

## 4. Reconnection within 5 minutes

- [ ] While live, cut the network for a few seconds (airplane mode on, then off), or put the app in the background and come back.
- [ ] The session resumes without a new Face ID and without anything on the Mac.
- [ ] After more than 5 minutes away, a new Remote desktop session asks for Face ID again.

## 5. Device revoked on the Mac

- [ ] On the Mac, in Settings, Remote desktop, click Remove next to the iPhone. The session ends on the iPhone.
- [ ] Daemon log: `presence_forgotten` for that device.
- [ ] On the iPhone, open Remote desktop again. Face ID enrolls a new key (`presence_registered` in the log) and the stream goes live again, because the device is still approved on the account.
- [ ] Revoke the iPhone on the account (Fondation Connect, Devices, Revoke). Remote desktop is refused at the Connect handshake, with nothing to approve on the Mac.

## 6. Face ID changed on the phone

- [ ] On the iPhone, in Settings, Face ID & Passcode, add an alternate appearance (or reset Face ID and enroll again).
- [ ] Open Remote desktop. Face ID is asked (it may be asked twice this one time: once for the old key, which no longer works, once for the new one).
- [ ] Daemon log: `presence_registered` (the new key replaces the old one), then `presence_verified`. The stream goes live with no alert on the Mac.
- [ ] The next connection asks for Face ID once, as usual.

## 7. Stale device list (optional)

- [ ] Stop the Mac's access to the account server for more than 24 hours (or set the clock forward on a test Mac).
- [ ] Remote desktop then falls back to the Allow panel on the Mac (`presence_ignored_device_list_stale` in the log).
