# Connection problems

## On the Mac

### "Fondation service is not running"

Fondation runs a background service (`fondationd`) that starts your agents.

1. Click **Restart** in the message or in the welcome guide.
2. If it stops again, quit Fondation and open it again.
3. Still failing? Choose **Help > Report a Problem…**. The report includes the end of the service
   log, with secrets removed, which is what we need to find the cause.

The service log is at `~/Library/Application Support/Fondation/fondationd.log`.

### An agent says it is not installed or not signed in

- Open **Help > Welcome**. The agent row shows what is missing: **Set up** installs it,
  **Sign in** opens your browser.
- Installed it yourself in Terminal? Click **Check again**.
- `npm` not found: install Node.js first, or use the install button in the guide.
- Signed in but still refused: sign in again from **Settings > AI providers**.

## On the iPhone

### "No Mac paired"

The phone has never been paired. Tap **Pair with your Mac** and follow
[Pair your iPhone](pairing.md).

### "Reconnecting to <Mac>" or "<Mac> is offline"

The phone was paired but cannot reach the Mac right now. Your chats stay readable; messages you
send wait until the Mac is back.

1. Check that the Mac is awake and Fondation is open.
2. Same network? Both devices must be on the same Wi-Fi, unless you use Fondation Connect or
   Tailscale.
3. Away from home: sign in to Fondation Connect on both devices.
4. Turn on **Keep reachable when Fondation is closed** on the Mac.
5. Mac on battery? macOS may put it to sleep. Plug it in, or turn on **Keep awake while agents work** in the Mac's
   settings while agents work.

### "Pair this device again"

The Mac removed this phone, or its pairing was reset. Show a new code on the Mac and scan it.

### "This iPhone is offline"

The phone itself has no network. Check Wi-Fi or cellular data.

## Still stuck

Send us a report: **Help > Report a Problem…** on the Mac, or
**Settings > About > Help & support > Help > Report a problem** on the iPhone. Describe what you
did and what you saw; the diagnostics file does the rest.
