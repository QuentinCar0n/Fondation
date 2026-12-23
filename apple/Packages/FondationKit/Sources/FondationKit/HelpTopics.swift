import Foundation

// In-app help, the same on Mac and iOS: short answers to the questions people ask first. The full
// pages live in docs/help/ (published at `FondationSupport.helpURL`); keep both in step.

public struct HelpTopic: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let symbol: String
    /// Paragraphs; each may use inline Markdown (bold, code, links).
    public let paragraphs: [String]
    /// Page of the online help, relative to `FondationSupport.helpURL`.
    public let page: String

    public var onlineURL: URL { FondationSupport.helpURL.appendingPathComponent(page) }
}

public enum HelpTopics {
    public static let all: [HelpTopic] = [gettingStarted, pairing, bots, shortcuts, connection, privacy]

    public static let gettingStarted = HelpTopic(
        id: "getting-started", title: "Getting started", symbol: "flag",
        paragraphs: [
            "Fondation runs your coding agents (Claude Code, Codex and others) on your Mac and keeps every chat, change and approval there.",
            "**1. Install an agent.** In the welcome guide, choose **Set up** next to Claude Code or Codex. You can also run the install command in Terminal, for example `npm install -g @anthropic-ai/claude-code` or `npm install -g @openai/codex`.",
            "**2. Sign in.** Choose **Sign in** next to the agent. Fondation uses your own Claude or ChatGPT account; it never sees your password.",
            "**3. Add a project.** Choose the folder the agent should work in.",
            "**4. Start a chat.** Type what you want done and press Return. Fondation asks before the agent does anything risky, unless you change its permissions.",
            "You can open the guide again at any time from **Help > Welcome** on the Mac.",
        ],
        page: "getting-started")

    public static let pairing = HelpTopic(
        id: "pairing", title: "Pair your iPhone", symbol: "iphone",
        paragraphs: [
            "Your iPhone talks to your Mac. Nothing runs on the phone itself.",
            "**On the Mac:** open **Settings > About > Mobile app** and click **iPhone and iPad**, or open the **Phone** step of the welcome guide. A QR code appears.",
            "**On the iPhone:** open Fondation, tap **Pair this iPhone**, then **Scan the code on your Mac**. If the Mac asks you to approve the device, check that both screens show the same code.",
            "Away from home, sign in to **Fondation Connect** on both devices, or use Tailscale, to reach the Mac from anywhere.",
        ],
        page: "pairing")

    public static let bots = HelpTopic(
        id: "bots", title: "Bots", symbol: "cpu",
        paragraphs: [
            "A bot is an agent that keeps running: it has its own memory, can answer on Telegram or iMessage, and can work on a schedule.",
            "Create one with **File > New Bot…** on the Mac. Each bot shows what it did today, what it is doing on screen, and asks before risky actions.",
            "Stop every bot at once with **Bots > Stop All Bots** or the stop shortcut in Settings.",
        ],
        page: "bots")

    public static let shortcuts = HelpTopic(
        id: "shortcuts", title: "Siri and Shortcuts", symbol: "mic",
        paragraphs: [
            "**Dictate with one press.** On the iPhone, open **Settings > Action Button**, swipe to **Controls** and pick **Dictate Chat**. Each press opens a new chat that is already listening.",
            "**In the iPhone Control Center or Lock Screen**, add the **Dictate Chat** or **New Chat** control.",
            "**In Shortcuts**, on the iPhone, the iPad and the Mac, Fondation can open a chat, send a message, start a task, and allow or decline a request.",
        ],
        page: "shortcuts")

    public static let connection = HelpTopic(
        id: "connection", title: "Connection problems", symbol: "wifi.exclamationmark",
        paragraphs: [
            "**The Mac shows \"Fondation service is not running\".** Choose **Restart** in the welcome guide or in **Settings > Maintenance**. If it keeps stopping, use **Help > Report a Problem** so we get the logs.",
            "**The iPhone says the Mac is offline.** Check that the Mac is awake and Fondation is open, then that both devices are on the same network, signed in to Fondation Connect, or on Tailscale. Turn on **Keep reachable** on the Mac so it answers with the app closed.",
            "**\"Pair this device again\".** The Mac removed this phone. Scan a new code from the Mac.",
            "**An agent says it is not signed in.** Run its sign-in again from **Settings > AI providers** on the Mac.",
        ],
        page: "troubleshooting-connection")

    public static let privacy = HelpTopic(
        id: "privacy", title: "Your data", symbol: "lock",
        paragraphs: [
            "Chats, code, diffs and terminals stay on your Mac, in a local database. Fondation sends no analytics.",
            "Your agents send your prompts and the code they read to their own provider (Anthropic for Claude Code, OpenAI for Codex), under your account with them.",
            "Fondation Connect relays encrypted traffic between your devices; the relay cannot read it.",
            "A problem report is only sent if you send it yourself. Its diagnostics zip removes tokens, keys, passwords, email addresses and your user name first.",
        ],
        page: "privacy")
}
