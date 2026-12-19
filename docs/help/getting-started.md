# Getting started

Fondation runs your coding agents (Claude Code, Codex and others) on your Mac. Every chat, file
change, terminal and approval stays on the Mac. The iPhone and iPad apps let you follow and answer
your agents from anywhere.

## What you need

- A Mac with macOS 15 or later.
- An account with Anthropic (for Claude Code) or OpenAI (for Codex). Fondation uses your own
  account; it never sees your password.
- Optional: an iPhone or iPad with iOS 18 or later.

## The welcome guide

The first time you open Fondation, a guide walks you through five steps. Each step is checked
live, so if you quit half way, the guide picks up where you left off the next time.

1. **Fondation service.** Fondation runs a small background service on your Mac that starts your
   agents. It starts on its own. If the guide says it is not running, click **Restart**.
2. **Claude Code or Codex.** Click **Set up** next to an agent to install it, then **Sign in**.
   You can also install it yourself in Terminal:

   ```sh
   npm install -g @anthropic-ai/claude-code   # Claude Code
   npm install -g @openai/codex               # Codex
   ```

   Then click **Check again** in the guide. Signing in opens your browser.
3. **A project folder.** Click **Choose folder…** and pick the folder your agent should work in.
   **Find my projects** can also list the folders you already used with Claude Code or Codex.
4. **Your iPhone (optional).** Click **Show code** and scan it with the Fondation app. See
   [Pair your iPhone](pairing.md). Click **Skip** if you don't want to now.
5. **Your first chat.** Click **Start a chat**, type what you want done, and press Return.

**Skip setup** closes the guide. You can open it again at any time with **Help > Welcome**.

## Your first chat

- Type a request in plain words, for example "Add a dark mode toggle to the settings page".
- The agent reads your project, proposes changes and asks before anything risky. The autonomy
  level in the composer decides how often it asks: **Ask first**, **Auto** or **Full access**.
- Changes show in the right panel. Review them, then keep or undo them.
- **Chat > Stop** (or the stop button) stops the agent at any time.

## Next steps

- [Pair your iPhone](pairing.md) to follow chats away from your desk.
- [Bots](bots.md) for agents that keep running on their own.
- **Help > Keyboard Shortcuts** for the full list of shortcuts.
