# Siri, Shortcuts and the Action button

Start a chat, dictate, send a message or answer a request without looking for the app. Everything
here works on iPhone and iPad (iOS 18 or later). Most actions are also in Shortcuts on the Mac.

## Dictate with one press

Set the Action button once, then each press opens a new chat that is already listening.

1. On the iPhone, open **Settings > Action Button**.
2. Swipe to **Controls**, tap **Choose a Control** and pick **Dictate Chat** under Fondation.
   Or swipe to **Shortcut** and pick **Dictate Chat** under Fondation.
3. Open Fondation once and dictate from the composer, so iOS can ask for the microphone.

A locked iPhone asks for Face ID first. If a dictation is already running, the press shows its draft
and keeps recording. Nothing is sent until you send it.

## Control Center and the Lock Screen

Edit Control Center or the Lock Screen, choose **Add a Control**, then **Dictate Chat** or
**New Chat** under Fondation.

## Actions in Shortcuts

| Action | What it does | Gives back |
|---|---|---|
| **New Chat** | Opens a new chat. Choose the project, agent, Mac, text, and **Dictate**. | |
| **Open Chat** | Opens a recent, pinned or searched chat. On iPhone and iPad, **Dictate** starts talking in it. | |
| **Send Message** | Sends text to a chat, without opening the app. | The chat |
| **Start Task** | Creates a chat in a project and sends its first message. | The new chat |
| **Get Chats** | Lists recent, pinned, working or waiting chats, in one project if you want. | Chats |
| **Get Mac Status** | Tells if your Mac answers, and how many chats work or need you. | Status |
| **Get Waiting Requests** | Lists what the agents ask you to allow. | Requests |
| **Allow Request** | Shows the request again, then allows it once. | |
| **Decline Request** | Declines one request. | |
| **Open Project** | Opens a new chat in a project. | |
| **Open Worktree** | Opens the latest chat of a worktree. | |
| **Open Pull Request** | Opens a pull request of a project by its number. | |
| **Stop**, **Pause** and **Resume Dictation** | Control the dictation that is running. | |

The results have details you can use in the next step, such as the state of a chat, its project, or
whether the Mac is reachable. Use them in personal automations: when you arrive at work, get the
waiting requests and show them.

**On the Mac**, New Chat takes a project only, and there is no dictation action.

## Allow and decline

- The device must be unlocked with Face ID, Touch ID or its passcode. The Mac asks for Touch ID or
  your password each time.
- An answer goes to the one request you chose. If it was answered in the meantime, the shortcut
  stops and says so. It never moves on to a newer request.
- A shortcut allows a request once. It can't allow a whole chat or change permissions.

## When your Mac can't be reached

- **Send Message** and **Start Task** keep your message and say so. It is sent when you open
  Fondation and the Mac is back. Running the shortcut again with the same words doesn't send it twice.
- **Allow Request** and **Decline Request** never wait: they fail and tell you why.
- **Get Mac Status** answers with **Reachable** off, so a shortcut can test it.
- **New Chat** still opens, and you can dictate a draft.

## Links

Use these addresses in **Open URLs**, a note or another app, on iPhone and iPad. A link only opens
and prepares. Its text waits in the composer, and a link never sends a message or answers a request.

| Link | Opens |
|---|---|
| `fondation://new` | A new chat |
| `fondation://new?dictate=1` | A new chat with dictation on |
| `fondation://new?project=ID&agent=ID&mac=ID&text=TEXT&dictate=1` | The same, with any of these choices |
| `fondation://thread/ID` | A chat |
| `fondation://thread/ID?text=TEXT` or `?dictate=1` | A chat, with text or dictation in its composer |
| `fondation://project/ID` | A new chat in a project |
| `fondation://worktree?path=/full/path` | The latest chat of a worktree |
| `fondation://pr/NUMBER` or `fondation://pr/NUMBER?project=ID` | A pull request |
| `fondation://approvals` | The chat that has waited longest for you |
| `fondation://status` | Your Macs and their connection |
| `fondation://mac/ID` | The app on another paired Mac |
| `fondation://dictation/start` | A new chat with dictation on |
| `fondation://dictation/stop`, `/pause` or `/resume` | Controls the dictation that is running |

Escape the text and the paths (a space is `%20`). To send or answer, use the actions above.
