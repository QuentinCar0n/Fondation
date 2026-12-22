# Your data

Fondation is built to keep your work on your Mac.

## What stays on your Mac

- Chats, prompts, answers, file changes, terminals and approvals, in a local database under
  `~/Library/Application Support/Fondation`.
- Your projects. Fondation never copies your code anywhere.
- Agent history and usage, read locally from Claude Code and Codex logs to find your projects and
  show your usage.

Fondation sends no analytics or product usage data.

## What leaves your Mac

- **Your agents talk to their provider.** Claude Code sends your prompts and the code it reads to
  Anthropic; Codex to OpenAI. This happens under your account with them and their privacy terms.
  Fondation does not add anything to it.
- **Fondation Connect (optional).** If you sign in, your devices reach each other through our
  relay. Traffic is end-to-end encrypted between your devices; the relay only passes encrypted
  bytes and cannot read them. The account service knows your email and the devices you linked, and
  sends notifications to your phone through Apple.
- **Central memory.** Memories are kept in a local database on your Mac. At the start of a turn,
  the memories that match your message are sent with it to the agent you use. At the end of a
  turn, the model chosen for thread titles (one of your agents) reads your message and the answer
  to propose memories, which wait for your approval; you can turn this off in Settings > Memory.
  Turns that used a health, finance or secret tool are never read.
- **Memory model.** To search memories by meaning, Fondation downloads a model
  (multilingual-e5-small, about 135 MB) once from Hugging Face. Memories are embedded on your Mac
  and never sent for this. Intel Macs skip this model and search by words only.
- **Memory backup (optional).** Threads go to the private git repository you choose; your
  memories go there too, encrypted with a key that stays in your Keychain.
- **Updates.** The Mac checks for new versions of Fondation.
- **Bot channels (optional).** A bot connected to Telegram talks to Telegram's servers.

## Your iPhone

The iPhone app keeps a cache of recent chats so they open instantly and stay readable offline. You
can clear it in **Settings > About > Client Storage** (advanced interface). Removing the phone from
the Mac stops its access immediately.

## Problem reports

"Report a Problem" never sends anything on its own. It opens an email (or the share sheet) with a
diagnostics zip attached, and you decide whether to send it. It is the same zip as
**Export diagnostics** in the diagnostics settings.

The zip contains:

- a summary: app, system and Fondation service versions, whether the Mac service answers and its
  health (memory, database size, number of chats and terminals, uptime), which agents are
  installed and signed in;
- crash, hang and performance reports kept on the device, and recent errors of the app;
- the end of the Fondation service log (from the Mac).

Before the zip is written, Fondation removes tokens, API keys, passwords, long opaque strings,
email addresses, your user name and the paths of your home folder. Open the zip and read it
before sending if you want.

The full privacy policy is in the app: **Settings > About > Privacy policy**.
