package app.fondation.android.ui.thread

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import app.fondation.android.data.CommandOutput
import app.fondation.android.ui.approvals.ThreadRequests
import app.fondation.android.ui.thread.feed.SkillInfo
import app.fondation.android.ui.thread.feed.ThreadCatalog
import app.fondation.android.ui.thread.feed.ThreadFeed
import app.fondation.android.ui.thread.status.StopWatch
import kotlinx.coroutines.flow.StateFlow
import uniffi.fondation_client_core.AssistantCitation
import uniffi.fondation_client_core.FollowUpLabel
import uniffi.fondation_client_core.RequestAction
import uniffi.fondation_client_core.TimelineAsset
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineFailure
import uniffi.fondation_client_core.TimelineUserMessage
import uniffi.fondation_client_core.TimelineWork
import app.fondation.android.AppGraph
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/**
 * What a row of the timeline can ask for, and what it needs to know beside its item. The same
 * object as long as the thread is on screen: read its values in the row, they are observed.
 */
interface TimelineActions {
    val threadId: String

    /** What is on screen came from the machine, and this device may act on the thread. */
    val canAct: Boolean
    /** A turn runs. */
    val running: Boolean
    /** This connection may act on the thread, whether or not the machine answers now. */
    val canOperate: Boolean
    /** Request ids whose answer is on its way: the buttons of the card wait. */
    val answering: Set<String>
    /** The answers to the cards an agent asks with. */
    val requests: ThreadRequests
    /** The run still waits for the answer of its request. */
    fun isLive(runId: String): Boolean

    /** The whole item as the machine sent it, for the functions of the core that read one. Off the main thread. */
    fun itemJson(itemId: String): String?

    // Answers.
    fun approve(requestId: String, approve: Boolean)
    fun answer(requestId: String, text: String)
    /** The other requests of an agent (secret, link, handoff, feedback). Null once taken, else what to show in the card. */
    suspend fun answerRequest(action: RequestAction): String?

    // Navigation.
    fun open(route: Route)
    /** Another thread: in the inspector when the tablet shows it, else as a page. */
    fun openThread(threadId: String)
    /** In the file viewer of the work panel. */
    fun openFile(path: String)
    fun openDiff(path: String)
    fun openAutomations()

    // Messages.
    /** Puts a text in the composer, after what is there. */
    fun insert(text: String)
    /** Adds the prompt of an artifact template to the draft, once. */
    fun useTemplate(prompt: String)
    fun send(text: String)
    fun fork(entry: TimelineEntry)
    fun quote(itemId: String, text: String)
    /** A quote the user already sent, read only. */
    fun openQuote(citation: AssistantCitation)
    fun editFromHere(entry: TimelineEntry, message: TimelineUserMessage, revertFiles: Boolean)
    fun readAloud(itemId: String, text: String)
    /** What is read now, for the button of its reply. */
    val reading: Reading?
    /** "Show full message" of a reply too large to format at once. */
    fun formatLarge(itemId: String, text: String)
    val skills: List<SkillInfo>

    /** What the machine decided of a message sent during a turn, null when it said nothing. */
    fun steerRecord(text: String): FollowUpLabel?
    fun alsoQueue(messageId: String)

    // Folds.
    fun setWorkOpen(work: TimelineWork, open: Boolean)
    fun setPlanOpen(planId: String, open: Boolean)
    fun setMessageOpen(itemId: String, open: Boolean)

    // Work.
    fun commandOutput(commandId: String): StateFlow<CommandOutput>
    fun retry(failure: TimelineFailure)
    /** Runs the last message again after a setup of the worktree that failed. */
    fun retrySetup()
    fun rollback(checkpointId: String)
    fun promoteSubagent(threadId: String)
}

/** A reply read aloud. [preparing]: no word was said yet. */
data class Reading(val text: String, val itemId: String?, val paused: Boolean = false, val preparing: Boolean = false)

/** What the slots, the menus and the panels of a thread share. */
interface ThreadScope {
    val threadId: String
    val state: ThreadState
    val navigator: Navigator
    val graph: AppGraph
    val actions: TimelineActions
    val panel: WorkPanelState
    /** The rows, and what the areas may put among them. */
    val feed: ThreadFeed
    val commands: ThreadCommands
    val catalog: ThreadCatalog
    val stopWatch: StopWatch
    val dialogs: MenuDialogs
    /** The reader is more than 240 dp from the end. */
    val awayFromEnd: Boolean
    fun scrollToEnd()
    /** Shows a message in the middle of the screen. */
    fun jumpTo(itemId: String)
    /** The mode the next message runs with, until the reader leaves the thread. */
    fun setRuntimeMode(mode: String)
    fun setQuote(quote: QuoteDraft?)
    fun removeAttachment(asset: TimelineAsset)
    fun openQuoteSheet()
    fun reload()
    fun dismissError()
}

data class ThreadMenuEntry(
    val label: String,
    val symbol: Sym? = null,
    val detail: String? = null,
    val destructive: Boolean = false,
    val enabled: Boolean = true,
    /** A switch or a choice: its state, null for a plain entry. */
    val checked: Boolean? = null,
    /** Another page of the menu, in place of [run]. */
    val choices: List<ThreadMenuEntry> = emptyList(),
    val run: () -> Unit = {},
)

/** The work panel beside a thread (tablet) or over it (phone). */
@Stable
class WorkPanelState(
    open: Boolean = false, surface: PanelSurface = PanelSurface.Changes, maximized: Boolean = false,
    drawer: Boolean = false, readerThread: String? = null,
) {
    var isOpen by mutableStateOf(open)
        private set
    var surface by mutableStateOf(surface)
    var maximized by mutableStateOf(maximized)
    /** Terminal under the composer (tablet). */
    var terminalDrawer by mutableStateOf(drawer)
        private set
    /** Thread read in the inspector instead of a surface: a sub-agent, a linked thread. */
    var readerThread by mutableStateOf(readerThread)
        private set

    /** A path for the Files or the Changes surface, which takes it when it shows. */
    var pendingFile by mutableStateOf<String?>(null)

    fun openFile(path: String, surface: PanelSurface = PanelSurface.Files) { pendingFile = path; open(surface) }
    fun open(surface: PanelSurface) { this.surface = surface; readerThread = null; isOpen = true }
    fun toggle(surface: PanelSurface) { if (isOpen && this.surface == surface && readerThread == null) close() else open(surface) }
    fun read(threadId: String) { readerThread = threadId; isOpen = true }
    fun close() { isOpen = false; readerThread = null; maximized = false }
    /** The drawer takes the place of the panel. */
    fun toggleTerminalDrawer() { close(); terminalDrawer = !terminalDrawer }

    companion object {
        val Saver: Saver<WorkPanelState, Any> = listSaver(
            save = { listOf(it.isOpen, it.surface.name, it.maximized, it.terminalDrawer, it.readerThread) },
            restore = { WorkPanelState(it[0] as Boolean, PanelSurface.valueOf(it[1] as String), it[2] as Boolean, it[3] as Boolean, it[4] as String?) },
        )
    }
}
