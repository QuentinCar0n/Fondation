# Pair your iPhone

The Fondation app for iPhone and iPad is a remote for your Mac. Agents keep running on the Mac;
the phone shows chats, approvals and changes, and sends your messages.

## Pair with a QR code

1. **On your Mac**, open Fondation and show the pairing code. Either:
   - open the **Phone** step of the welcome guide (**Help > Welcome**) and click **Show code**, or
   - open **Settings > About > Mobile app** and click **iPhone and iPad**.
2. **On your iPhone**, open Fondation and tap **Pair this iPhone**, then
   **Scan the code on your Mac**. Allow camera access when asked.
3. If your Mac requires approval for new devices, both screens show the same four-digit code.
   Check that they match, then approve on the Mac.

The phone says **Paired** and opens your chats. The Mac lists the phone under its paired devices.

No camera? Tap **Enter an address instead** and type the address shown on the Mac, or paste the
`fondation://pair?...` link copied from the Mac.

## Reach your Mac from anywhere

On the same Wi-Fi network, the phone talks to the Mac directly. Away from home, choose one:

- **Fondation Connect**: sign in with the same Fondation account on the Mac and the phone. Traffic
  is end-to-end encrypted; the relay cannot read it.
- **Tailscale**: if both devices are on your tailnet, Fondation uses it on its own.

Turn on **Keep reachable when Fondation is closed** on the Mac (Settings, Fondation Connect) so the
Mac answers even when the app window is closed.

## Remove a device

On the Mac, open the list of paired devices and remove the phone. The phone then says
**Pair this device again** and needs a new code.

## If pairing fails

| What you see | What to do |
|---|---|
| "This code is not a Fondation pairing code" | Scan the code from Fondation on your Mac, not another app. |
| "Camera access needed" | Open iOS Settings > Fondation and allow the camera, or paste the link. |
| The phone keeps saying "Connecting to your Mac…" | Check that the Mac is awake with Fondation open, and on the same network. Then scan again. |
| The code expired | Codes are valid for a short time. Show a new code on the Mac. |

More in [Connection problems](troubleshooting-connection.md).
