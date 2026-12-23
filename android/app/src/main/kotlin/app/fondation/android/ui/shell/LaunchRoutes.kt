package app.fondation.android.ui.shell

import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.thread.isRunningStatus
import uniffi.fondation_client_core.LaunchStart
import uniffi.fondation_client_core.OpeningScreen
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ShownScreen
import uniffi.fondation_client_core.launchBegin
import uniffi.fondation_client_core.launchEndCleanly
import uniffi.fondation_client_core.launchResume
import uniffi.fondation_client_core.launchRestoresLastThread
import uniffi.fondation_client_core.newChatProject
import uniffi.fondation_client_core.openingScreen
import uniffi.fondation_client_core.rememberRecentThread
import uniffi.fondation_client_core.rememberScreen
import uniffi.fondation_client_core.rememberedDraftProject
import uniffi.fondation_client_core.returnResetsStack

/**
 * The screen the app opens on, and the screen it remembers. The rules are in the core
 * (`settings::mobile_shell`); this class feeds them with the stack and the clock.
 */
class LaunchRoutes(
    private val settings: SettingsStore,
    /** A draft of this project (null: no project) holds a text that was not sent. */
    private val unsentDraft: (projectId: String?) -> Boolean = { false },
    private val now: () -> Double = { System.currentTimeMillis() / 1000.0 },
) {
    private var start: LaunchStart? = null
    private var leftAt: Double? = null
    private var leftOn: List<Route>? = null

    /** Once per process, before the first screen is chosen. */
    fun begin() { settings.save("launch") { start = launchBegin(settings.state) } }

    /** Path and project of the new chat, at a cold launch. */
    fun opening(): Pair<List<Route>, String?> {
        val draft = rememberedDraftProject(settings.state)
        val unsent = draft != null && unsentDraft(draft.ifEmpty { null })
        val restoring = start?.let { launchRestoresLastThread(it, now()) } ?: false
        val path = when (val screen = openingScreen(settings.state, restoring, unsent)) {
            OpeningScreen.NewChat -> emptyList()
            OpeningScreen.ChatList -> listOf(Route.ChatsList)
            is OpeningScreen.Thread -> listOf(Route.Thread(screen.threadId))
        }
        return path to if (unsent) draft?.ifEmpty { null } else newChatProject(settings.state)
    }

    /** Remembers the top of the Chats stack. Pages that are not chats change nothing. */
    fun record(state: ShellState, shell: ShellView?) {
        val screen = when (val top = state.chats.lastOrNull()) {
            is Route.Thread -> ShownScreen.Thread(top.threadId, shell?.activeThreads?.firstOrNull { it.id == top.threadId }?.projectId)
            is Route.Draft -> ShownScreen.Draft(top.projectId)
            is Route.Home -> ShownScreen.Draft(top.projectId)
            null -> ShownScreen.NewChat(state.homeProject)
            Route.ChatsList -> ShownScreen.ChatList
            else -> return
        }
        settings.save("last screen") {
            rememberScreen(settings.state, screen)
            if (screen is ShownScreen.Thread) rememberRecentThread(settings.state, screen.threadId)
        }
    }

    fun toBackground(state: ShellState) {
        leftAt = now()
        leftOn = state.chats
        settings.save("launch") { launchEndCleanly(settings.state, now()) }
    }

    /** True when the app was away long enough to go back to its opening screen. */
    fun toForeground(state: ShellState, shell: ShellView?): Boolean {
        val since = leftAt ?: return false
        val before = leftOn
        leftAt = null
        leftOn = null
        settings.save("launch") { launchResume(settings.state) }
        val top = state.chats.lastOrNull()
        // A link already moved the user, or a new chat is on screen: stay.
        if (state.chats != before || top == null || top is Route.Draft || top is Route.Home) return false
        val thread = shell?.activeThreads?.firstOrNull { it.id == (top as? Route.Thread)?.threadId }
        val live = thread != null && (isRunningStatus(thread.status) || thread.pendingApprovals > 0u || thread.queuedTurns > 0u)
        return returnResetsStack(settings.state, now() - since, live)
    }
}
