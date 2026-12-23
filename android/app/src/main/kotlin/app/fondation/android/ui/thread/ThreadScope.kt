package app.fondation.android.ui.thread

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import app.fondation.android.AppGraph
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** What a row of the timeline can ask for. */
interface TimelineActions {
    val threadId: String
    /** Request ids whose answer is on its way: the buttons of the card wait. */
    val answering: Set<String>
    fun approve(requestId: String, approve: Boolean)
    fun answer(requestId: String, text: String)
    fun open(route: Route)
    /** Another thread: in the inspector when the tablet shows it, else as a page. */
    fun openThread(threadId: String)
    /** Puts a text in the composer, after what is there. */
    fun insert(text: String)
}

/** What the slots, the menus and the panels of a thread share. */
interface ThreadScope {
    val threadId: String
    val state: ThreadState
    val navigator: Navigator
    val graph: AppGraph
    val actions: TimelineActions
    val panel: WorkPanelState
}

data class ThreadMenuEntry(
    val label: String,
    val symbol: Sym? = null,
    val detail: String? = null,
    val destructive: Boolean = false,
    val enabled: Boolean = true,
    val run: () -> Unit,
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
