package app.fondation.android.ui.shell

import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.serialization.Serializable
import uniffi.fondation_client_core.NavigationSection

enum class Tab { Chats, PullRequests, Usage, Settings }

/** Text for the composer of a thread or of a draft, put there once and never sent by itself. */
@Serializable
data class PendingInsert(val threadId: String?, val projectId: String?, val text: String, val notice: String? = null)

/** Commands of the palette that the open thread carries out. */
enum class ThreadCommand { Files, Terminal, Review }

/**
 * Where the user is. One state for the phone and the tablet: folding or unfolding a device, or
 * resizing its window, keeps the thread, the stacks and the sheets.
 */
@Serializable
data class ShellState(
    val tab: Tab = Tab.Chats,
    /** Chats, over the new chat screen. [Route.ChatsList] is only ever its first element. */
    val chats: List<Route> = emptyList(),
    val pullRequests: List<Route> = emptyList(),
    val usage: List<Route> = emptyList(),
    val settings: List<Route> = emptyList(),
    /** Phone: Settings is a sheet, opened from the account button. */
    val settingsOpen: Boolean = false,
    /** Sheets and covers, the one in front last. Each holds its own stack. */
    val sheets: List<List<Route>> = emptyList(),
    val palette: Boolean = false,
    /** Tablet: the list of chats shows this project only. */
    val projectFilter: String? = null,
    /** Project of the new chat screen at the root. */
    val homeProject: String? = null,
    /** Grows when the new chat screen owes a fresh draft. */
    val homeGeneration: Int = 0,
    /** The New chat button was pressed: the composer takes the keyboard. */
    val focusHome: Boolean = false,
    val insert: PendingInsert? = null,
    /** Threads the machine does not know (a link, a saved id). */
    val unavailable: Set<String> = emptySet(),
    /** Tablet: the thread that was selected when the machine said it does not exist. */
    val lastUnavailable: String? = null,
    /** The stack the app opened by itself: a link replaces it instead of stacking on it. */
    val auto: List<Route>? = null,
) {
    val listOpen: Boolean get() = chats.firstOrNull() == Route.ChatsList

    /** The thread on screen in Chats, for the commands that act on it. */
    val openThread: String? get() = ((if (tab == Tab.Chats) chats.lastOrNull() else null) as? Route.Thread)?.threadId

    /** Tablet: what the detail column starts on. Null is the new chat screen. */
    val selection: Route? get() = chats.firstOrNull { it != Route.ChatsList }?.takeIf { it is Route.Thread || it is Route.Draft }

    val atChatsHome: Boolean get() = tab == Tab.Chats && chats.isEmpty() && sheets.isEmpty() && !settingsOpen && !focusHome
}

enum class StackId { Chats, PullRequests, Usage, Settings }

/**
 * The one place that moves the user (`MobileNativeRoot`, `PadNavigationModel`). Screens go through
 * their [Navigator]; links, notifications and the palette call this directly.
 */
class ShellModel(
    initial: ShellState = ShellState(),
    private val sections: () -> List<NavigationSection> = { NavigationSection.entries },
    /** Project of a new chat: the last one used, or none. */
    private val newChatProject: () -> String? = { null },
    /** Something was shared with the app and waits for a project. */
    private val shareWaits: () -> Boolean = { false },
    private val selectReview: (issues: Boolean) -> Unit = {},
) {
    private val _state = MutableStateFlow(initial)
    val state: StateFlow<ShellState> = _state.asStateFlow()

    private val _commands = MutableSharedFlow<ThreadCommand>(extraBufferCapacity = 4, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    val threadCommands: SharedFlow<ThreadCommand> = _commands.asSharedFlow()

    /** Set by the frame: the tablet has Settings as a tab, the phone as a sheet. */
    var tablet: Boolean = false
        private set

    fun setTablet(value: Boolean) {
        if (tablet == value) return
        tablet = value
        update {
            when {
                value && it.settingsOpen -> it.copy(tab = Tab.Settings, settingsOpen = false)
                !value && it.tab == Tab.Settings -> it.copy(tab = Tab.Chats, settingsOpen = true)
                else -> it
            }
        }
    }

    // Tabs

    /** The tabs on screen. Chats stays when it is hidden: it then says that every section may be hidden. */
    fun visibleTabs(): List<Tab> {
        val shown = sections()
        return Tab.entries.filter {
            when (it) {
                Tab.Chats -> true
                Tab.PullRequests -> NavigationSection.PULL_REQUESTS in shown || NavigationSection.ISSUES in shown
                Tab.Usage -> NavigationSection.USAGE in shown
                Tab.Settings -> tablet
            }
        }
    }

    /** A hidden tab gives Chats. */
    fun select(tab: Tab) = update {
        if (tab == Tab.Settings && !tablet) it.copy(settingsOpen = true)
        else it.copy(tab = if (tab in visibleTabs()) tab else Tab.Chats, focusHome = false)
    }

    fun openIssues() { selectReview(true); select(Tab.PullRequests) }

    /** Called when the hidden sections change. */
    fun applySections() = update { if (it.tab in visibleTabs()) it else it.copy(tab = Tab.Chats) }

    // Chats

    /** Opens the full list, or closes it: the pager of the phone. */
    fun setListOpen(open: Boolean) = update {
        when {
            it.listOpen == open || it.chats.any { r -> r != Route.ChatsList } -> it
            else -> it.withChats(if (open) listOf(Route.ChatsList) else emptyList())
        }
    }

    /** A row, the palette, a linked thread: the thread alone, over the list when it was open. */
    fun openThread(id: String) = update {
        it.front().withChats(it.listBase() + Route.Thread(id)).copy(unavailable = it.unavailable - id, lastUnavailable = null)
    }

    fun openDraft(projectId: String?, insert: PendingInsert? = null) = update {
        it.front().withChats(it.listBase() + Route.Draft(projectId)).copy(insert = insert ?: it.insert, lastUnavailable = null)
    }

    /**
     * New chat, always the same: the screen of the root, empty, with the keyboard up. A share that
     * waits goes to Choose project first, which keeps it for the project.
     */
    fun compose() = update {
        val front = it.front().copy(lastUnavailable = null, homeProject = it.projectFilter ?: newChatProject())
        if (shareWaits() && !tablet) front.withChats(listOf(Route.ChooseProject))
        else front.withChats(emptyList()).copy(focusHome = true, homeGeneration = it.homeGeneration + 1)
    }

    /** The composer of the new chat has the keyboard. */
    fun homeFocused() = update { it.copy(focusHome = false) }

    fun setHomeProject(projectId: String?) = update { it.copy(homeProject = projectId) }

    fun filterProject(projectId: String?) = update { it.copy(projectFilter = projectId, homeProject = projectId ?: newChatProject()) }

    /**
     * A thread or a page asked for from outside (a notification, a link). What is in front closes;
     * the page replaces a stack the app opened by itself and never stacks on itself.
     */
    fun openFromOutside(route: Route) = update {
        val clean = it.front()
        when {
            route.presentation != Presentation.Push -> clean.copy(sheets = listOf(listOf(route)))
            it.auto != null && it.auto == it.chats && !it.listOpen -> clean.withChats(listOf(route))
            it.chats.lastOrNull() == route -> clean
            else -> clean.withChats(it.chats + route)
        }.let { s -> if (route is Route.Thread) s.copy(unavailable = s.unavailable - route.threadId, lastUnavailable = null) else s }
    }

    /**
     * A draft became a thread, or a thread was forked. [firstMessage]: only when the draft that sent
     * it is still on screen; from the new chat screen the thread opens over it.
     */
    fun replaceTop(threadId: String, firstMessage: Boolean) = update {
        val thread = Route.Thread(threadId)
        val top = it.chats.lastOrNull()
        when {
            firstMessage && (it.tab != Tab.Chats || !(top == null || top is Route.Draft || top is Route.Home)) -> it
            top == null || top == Route.ChatsList -> it.withChats(it.chats + thread)
            else -> it.withChats(it.chats.dropLast(1) + thread)
        }.copy(lastUnavailable = null)
    }

    /** The machine does not know the thread: its screen says so. */
    fun threadNotFound(id: String) = update {
        val gone = it.copy(unavailable = it.unavailable + id)
        if (tablet && it.selection == Route.Thread(id)) gone.withChats(it.listBase()).copy(lastUnavailable = id) else gone
    }

    /** A pull request asks for a thread with a text in its composer. */
    fun startThread(projectId: String, threadId: String?, text: String) {
        val insert = PendingInsert(threadId, projectId.takeIf { threadId == null }, text)
        if (threadId != null) { openThread(threadId); update { it.copy(insert = insert) } } else openDraft(projectId, insert)
    }

    /** Gives the text that waits for this composer, once. */
    fun takeInsert(threadId: String?, projectId: String?): PendingInsert? {
        val waiting = _state.value.insert?.takeIf { it.threadId == threadId && (threadId != null || it.projectId == projectId) } ?: return null
        update { it.copy(insert = null) }
        return waiting
    }

    /** Pairing is done, or a machine was chosen. */
    fun paired() = update { ShellState(homeProject = newChatProject(), homeGeneration = it.homeGeneration + 1) }

    fun projectAdded(projectId: String?) = openDraft(projectId)

    fun showPullRequest(projectId: String, number: Long) {
        selectReview(false)
        update { it.front().copy(tab = Tab.PullRequests, pullRequests = listOf(Route.PullRequest(projectId, number))) }
    }

    fun openSettings(page: String? = null) = update {
        when {
            page != null -> it.copy(sheets = it.sheets + listOf(listOf(Route.SettingsPage(page))), palette = false)
            tablet -> it.copy(tab = Tab.Settings, sheets = emptyList(), palette = false)
            else -> it.copy(settingsOpen = true, palette = false)
        }
    }

    fun closeSettings() = update { it.copy(settingsOpen = false, settings = emptyList(), tab = if (it.tab == Tab.Settings) Tab.Chats else it.tab) }

    fun setPalette(open: Boolean) = update { it.copy(palette = open) }

    fun send(command: ThreadCommand) { _commands.tryEmit(command) }

    // Stacks

    /** Opens a route from a screen of [stack]: pushed there, or shown as a sheet over all. */
    fun open(route: Route, stack: StackId) = update {
        when {
            route is Route.Settings -> if (tablet) it.copy(tab = Tab.Settings) else it.copy(settingsOpen = true)
            route.presentation != Presentation.Push -> it.copy(sheets = it.sheets + listOf(listOf(route)))
            it.stack(stack).lastOrNull() == route -> it
            else -> it.withStack(stack, it.stack(stack) + route)
        }
    }

    /** Tablet: a row of the sidebar shows its page alone in the detail column. */
    fun openAlone(route: Route, stack: StackId) = update {
        if (route.presentation != Presentation.Push) it.copy(sheets = it.sheets + listOf(listOf(route))) else it.withStack(stack, listOf(route))
    }

    fun replace(route: Route, stack: StackId, root: Boolean = false) = update {
        it.withStack(stack, if (root) listOf(route) else it.stack(stack).dropLast(1) + route)
    }

    fun back(stack: StackId) = update { it.withStack(stack, it.stack(stack).dropLast(1)) }

    fun popToRoot(stack: StackId) = update { it.withStack(stack, emptyList()) }

    // Sheets

    fun openInSheet(route: Route) = update {
        if (route.presentation != Presentation.Push || it.sheets.isEmpty()) it.copy(sheets = it.sheets + listOf(listOf(route)))
        else it.copy(sheets = it.sheets.dropLast(1) + listOf(it.sheets.last() + route))
    }

    /** Back in the sheet in front: its last page, or the sheet itself. */
    fun backInSheet() = update {
        val top = it.sheets.lastOrNull() ?: return@update it
        it.copy(sheets = it.sheets.dropLast(1) + if (top.size > 1) listOf(top.dropLast(1)) else emptyList())
    }

    fun closeSheet() = update { it.copy(sheets = it.sheets.dropLast(1)) }

    // Launch

    /** The opening screen, at a cold launch or after a long absence. */
    fun opening(path: List<Route>, homeProject: String?) = update {
        it.front().copy(chats = path, auto = path.takeIf { p -> p.isNotEmpty() }, homeProject = homeProject, homeGeneration = it.homeGeneration + 1, focusHome = false)
    }

    private fun update(change: (ShellState) -> ShellState) = _state.update(change)

    /** Chats in front of everything. */
    private fun ShellState.front() = copy(tab = Tab.Chats, settingsOpen = false, sheets = emptyList(), palette = false, focusHome = false)

    /** The full list stays under a chat opened from it. */
    private fun ShellState.listBase(): List<Route> = if (listOpen) listOf(Route.ChatsList) else emptyList()

    private fun ShellState.withChats(path: List<Route>): ShellState {
        val left = chats.any { it.leavesHome } && path.none { it.leavesHome }
        return copy(
            chats = path, focusHome = false, auto = auto.takeIf { it == path },
            homeGeneration = if (left) homeGeneration + 1 else homeGeneration,
            homeProject = if (left) projectFilter ?: newChatProject() else homeProject,
        )
    }

    private fun ShellState.withStack(id: StackId, path: List<Route>): ShellState = when (id) {
        StackId.Chats -> withChats(path)
        StackId.PullRequests -> copy(pullRequests = path)
        StackId.Usage -> copy(usage = path)
        StackId.Settings -> copy(settings = path)
    }
}

fun ShellState.stack(id: StackId): List<Route> = when (id) {
    StackId.Chats -> chats
    StackId.PullRequests -> pullRequests
    StackId.Usage -> usage
    StackId.Settings -> settings
}
