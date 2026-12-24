package app.fondation.android.ui.chats

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.SettingsStore
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import uniffi.fondation_client_core.ChatBulkPlan
import uniffi.fondation_client_core.ChatList
import uniffi.fondation_client_core.ChatListInput
import uniffi.fondation_client_core.ConnectionPhase
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.SettingValue
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.chatBulkPlan
import uniffi.fondation_client_core.chatList
import uniffi.fondation_client_core.connectionPhase
import uniffi.fondation_client_core.isAdvancedMode
import uniffi.fondation_client_core.pinnedOrderAfterStep
import uniffi.fondation_client_core.projectGrouping
import uniffi.fondation_client_core.searchHistoryWith

/** Keys of the settings this list reads or writes. */
internal object ChatKeys {
    const val WORKING_SECTION = "fondation.mobile.workingSection"
    const val GROUPING = "fondation.mobile.projectGrouping"
    const val SHELF_WORKING = "fondation.mobile.shelf.working"
    const val SHELF_SNOOZED = "fondation.mobile.shelf.snoozed"
    const val SHELF_SETTLED = "fondation.mobile.shelf.settled.v2"
    const val FOLDED = "fondation.mobile.folders.collapsed"
    const val FOLDED_GROUPS = "fondation.mobile.groups.collapsed"
    const val HISTORY = "fondation.mobile.threadSearchHistory"
    const val SWIPE_FULL = "fondation.mobile.threadSwipeFull"
    const val SWIPE_SECOND = "fondation.mobile.threadSwipeSecondary"
    const val ROW_LAYOUT = "fondation.mobile.threadRowLayout"
    const val TITLE_FORM = "fondation.mobile.titleForm"
}

enum class SearchPhase { Idle, Pending, Failed, Done }

enum class UndoKind { Settled, Snoozed, Unpinned, Archived }

/** What the undo bar can take back. [threads]: each id with the wake time it had. */
data class UndoNotice(val id: Long, val kind: UndoKind, val threads: Map<String, Long?>)

data class ChatsState(
    val list: ChatList? = null,
    val shell: ShellView? = null,
    val extras: ChatsExtras = ChatsExtras(),
    val phase: ConnectionPhase = ConnectionPhase.CONNECTING,
    val query: String = "",
    val searchPhase: SearchPhase = SearchPhase.Idle,
    val projectFilter: String? = null,
    val refreshing: Boolean = false,
    /** Null: not selecting. */
    val selection: Set<String>? = null,
    val undo: UndoNotice? = null,
    val advanced: Boolean = false,
    /** Keys of the shelves that are open. */
    val openShelves: Set<String> = emptySet(),
    val folded: Set<String> = emptySet(),
    val foldedGroups: Set<String> = emptySet(),
    val showAllChats: Boolean = false,
    val settledShown: Int = SETTLED_FIRST,
) {
    fun thread(id: String): ThreadView? = shell?.activeThreads?.firstOrNull { it.id == id } ?: extras.settled.firstOrNull { it.id == id }
    val plan: ChatBulkPlan get() = chatBulkPlan(selection.orEmpty().mapNotNull(::thread), System.currentTimeMillis())
}

/** Settled chats before "Show more". */
const val SETTLED_FIRST = 10

/** Something the screen says or does once. */
sealed interface ChatsEvent {
    data class Success(val title: String) : ChatsEvent
    data class Failure(val title: String, val message: String, val retry: (() -> Unit)? = null) : ChatsEvent
    /** The thread on screen is gone. */
    data class CloseThread(val ids: List<String>) : ChatsEvent
}

class ChatsViewModel(
    private val repo: FondationRepository,
    private val api: DaemonApi,
    private val settings: SettingsStore,
    private val now: () -> Long = System::currentTimeMillis,
    private val compute: CoroutineDispatcher = Dispatchers.Default,
) : ViewModel() {
    private data class Local(
        val query: String = "", val searchPhase: SearchPhase = SearchPhase.Idle, val hits: Set<String> = emptySet(),
        val projectFilter: String? = null, val refreshing: Boolean = false, val selection: Set<String>? = null, val undo: UndoNotice? = null,
        val showAllChats: Boolean = false, val settledShown: Int = SETTLED_FIRST,
    )

    private val data = ChatsData(api)
    private val actions = ChatActions(api)
    private val local = MutableStateFlow(Local())
    private val _events = Channel<ChatsEvent>(Channel.BUFFERED)
    val events: Flow<ChatsEvent> = _events.receiveAsFlow()

    private var searchJob: Job? = null
    private var undoJob: Job? = null
    private var undoId = 0L

    /** The times of the rows move with the minute. */
    private val minute: Flow<Long> = flow { while (true) { emit(now()); delay(60_000 - now() % 60_000) } }

    private data class Machine(val shell: ShellView?, val phase: ConnectionPhase)

    private val machine: Flow<Machine> = combine(repo.shell, repo.connection, repo.attached) { shell, connection, attached ->
        val tried = attached != null && connection == ConnectionState.OFFLINE
        Machine(shell, connectionPhase(connection == ConnectionState.ONLINE, shell != null, false, tried))
    }.distinctUntilChanged()

    // The minute only runs while the list is on screen.
    val state: StateFlow<ChatsState> = combine(machine, data.extras, local, settings.revision, minute) { m, extras, l, _, at ->
        val chats = m.shell?.let { chatList(input(it, m.phase, extras, l, at)) }
        ChatsState(
            chats, m.shell, extras, m.phase, l.query, l.searchPhase, l.projectFilter, l.refreshing, l.selection, l.undo, isAdvancedMode(settings.state),
            SHELVES.filter { settings.bool(it) }.toSet(), list(ChatKeys.FOLDED).toSet(), list(ChatKeys.FOLDED_GROUPS).toSet(), l.showAllChats, l.settledShown,
        )
    }.flowOn(compute).stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), ChatsState())

    private fun input(shell: ShellView, phase: ConnectionPhase, extras: ChatsExtras, l: Local, at: Long) = ChatListInput(
        threads = shell.activeThreads, settled = extras.settled, archived = extras.archived, projects = shell.projects, settledCount = shell.settledCount,
        phase = phase, grouping = projectGrouping(settings.text(ChatKeys.GROUPING)), repositories = extras.repositories,
        byProject = settings.bool(SettingKeys.GROUP_BY_PROJECT), workingSection = settings.bool(ChatKeys.WORKING_SECTION),
        projectFilter = l.projectFilter, query = l.query, messageHits = l.hits.toList(), goals = extras.goals.toList(),
        botThreads = extras.botThreads.toList(), pullRequests = emptyList(), linkedPullRequests = extras.pullRequests.mapValues { it.value.toULong() }, nowMs = at,
    )

    init {
        viewModelScope.launch {
            repo.connection.map { it == ConnectionState.ONLINE }.distinctUntilChanged().filter { it }.collect { loadExtras() }
        }
        viewModelScope.launch { repo.attached.drop(1).collect { data.clear(); local.value = Local() } }
        val shell = repo.shell.filterNotNull()
        viewModelScope.launch { shell.map { it.activeThreads.size }.distinctUntilChanged().drop(1).collect { data.links() } }
        viewModelScope.launch { shell.map { it.settledCount }.distinctUntilChanged().drop(1).collect { data.settled(); data.archived() } }
        viewModelScope.launch { shell.map { s -> s.projects.map { it.id to it.rootPath } }.distinctUntilChanged().drop(1).collect { data.repositories() } }
        viewModelScope.launch {
            shell.map { s -> s.activeThreads.filter { it.runStartedAtMs != null }.map { it.id } }.distinctUntilChanged().drop(1).collect { data.goals() }
        }
    }

    private suspend fun loadExtras() {
        data.settled()
        data.archived()
        data.bots()
        data.repositories()
        data.goals()
        data.links()
        data.backup()
    }

    /** Every 20 s while the list is on screen. */
    suspend fun watchPressure() { while (true) { if (repo.connection.value == ConnectionState.ONLINE) data.pressure(); delay(PRESSURE_EVERY_MS) } }

    fun refresh() {
        if (local.value.refreshing) return
        local.update { it.copy(refreshing = true) }
        viewModelScope.launch {
            try {
                repo.call { refreshShell() }
                loadExtras()
            } finally {
                local.update { it.copy(refreshing = false) }
            }
        }
    }

    // Search and filters

    fun search(text: String) {
        val before = local.value.query
        if (text.isEmpty() && before.isNotEmpty()) rememberSearch(before)
        val query = text.trim()
        val same = query == before.trim()
        local.update { it.copy(query = text, hits = if (same) it.hits else emptySet(), searchPhase = if (query.isEmpty()) SearchPhase.Idle else if (same) it.searchPhase else SearchPhase.Pending) }
        if (same) return
        searchJob?.cancel()
        if (query.isEmpty()) return
        searchJob = viewModelScope.launch {
            delay(SEARCH_PAUSE_MS)
            val hits = data.messageHits(query)
            local.update { it.copy(hits = hits.orEmpty(), searchPhase = if (hits == null) SearchPhase.Failed else SearchPhase.Done) }
        }
    }

    fun rememberSearch(query: String = local.value.query) {
        val kept = history()
        val next = searchHistoryWith(kept, query)
        if (next != kept) saveList(ChatKeys.HISTORY, next)
    }

    fun history(): List<String> = list(ChatKeys.HISTORY)
    fun clearHistory() { saveList(ChatKeys.HISTORY, emptyList()); search("") }

    fun filterProject(id: String?) = local.update { it.copy(projectFilter = id) }

    // Folds

    fun toggleAllChats() = local.update { it.copy(showAllChats = !it.showAllChats) }
    fun showMoreSettled(more: Int) = local.update { it.copy(settledShown = it.settledShown + more) }

    fun toggleFold(key: String, id: String) {
        val folds = list(key).toSet()
        saveList(key, (if (id in folds) folds - id else folds + id).sorted())
    }

    private fun list(key: String): List<String> =
        (settings.state.setting(key) as? SettingValue.Json)?.let { runCatching { Json.decodeFromString<List<String>>(it.value) }.getOrNull() }.orEmpty()

    private fun saveList(key: String, value: List<String>) { settings.save(key) { settings.state.setSetting(key, SettingValue.Json(Json.encodeToString(value))) } }

    // Selection

    fun select(ids: Set<String>?) = local.update { it.copy(selection = ids) }
    fun toggle(id: String) = local.update { l -> l.copy(selection = l.selection?.let { if (id in it) it - id else it + id }) }
    fun toggleAll() {
        val all = state.value.list?.selectableIds.orEmpty().toSet()
        local.update { it.copy(selection = if (all.isNotEmpty() && it.selection.orEmpty().containsAll(all)) emptySet() else all) }
    }

    // Threads

    fun visited(id: String) { rememberSearch(); viewModelScope.launch { repo.call { markThreadVisited(id) } } }

    fun markUnread(ids: List<String>) {
        select(null)
        viewModelScope.launch { ids.forEach { id -> repo.call { markThreadUnread(id) } } }
    }

    fun settle(ids: List<String>): Unit = write(ids, UndoKind.Settled, "Could not settle thread", { "Could not settle $it threads" }, ::settle) {
        actions.settle(it, true).also { data.settled() }
    }

    fun unsettle(ids: List<String>): Unit = write(ids, null, "Could not un-settle thread", { "Could not un-settle $it threads" }, ::unsettle) {
        actions.settle(it, false).also { data.settled() }
    }

    fun snooze(ids: List<String>, until: Long): Unit =
        write(ids, UndoKind.Snoozed, "Could not snooze thread", { "Could not snooze $it threads" }, { snooze(it, until) }) { list -> actions.snooze(list.associateWith { until }) }

    fun wake(ids: List<String>): Unit = write(ids, null, "Could not wake thread", { "Could not wake $it threads" }, ::wake) { list -> actions.snooze(list.associateWith { null }) }
    fun pin(ids: List<String>): Unit = write(ids, null, "Could not pin thread", { "Could not pin $it threads" }, ::pin) { actions.pin(it, true) }
    fun unpin(ids: List<String>): Unit = write(ids, UndoKind.Unpinned, "Could not unpin thread", { "Could not unpin $it threads" }, ::unpin) { actions.pin(it, false) }

    fun rename(id: String, title: String) {
        if (title.isNotBlank()) write(listOf(id), null, "Could not rename thread", { "Could not rename thread" }, { rename(id, title) }) { actions.rename(id, title.trim()) }
    }

    /**
     * One change on several threads. The machine's refusals become one alert, with "Try again" for
     * the threads it refused; the undo bar holds the ones it took.
     */
    private fun write(
        ids: List<String>, undo: UndoKind?, one: String, several: (Int) -> String, retry: (List<String>) -> Unit, run: suspend (List<String>) -> Map<String, String>,
    ) {
        if (ids.isEmpty()) return
        val snoozes = ids.associateWith { state.value.thread(it)?.snoozedUntilMs }
        select(null)
        viewModelScope.launch {
            val failures = run(ids)
            repo.call { refreshShell() }
            val done = snoozes - failures.keys
            if (undo != null && done.isNotEmpty()) offerUndo(undo, done)
            if (undo == UndoKind.Settled && done.isNotEmpty()) closeThreads(done.keys)
            report(failures, one, several, retry)
        }
    }

    private suspend fun closeThreads(ids: Collection<String>) { _events.send(ChatsEvent.CloseThread(ids.toList())) }

    private suspend fun report(failures: Map<String, String>, one: String, several: (Int) -> String, retry: ((List<String>) -> Unit)?) {
        val first = failures.values.minOrNull() ?: return
        val failed = failures.keys.sorted()
        _events.send(ChatsEvent.Failure(if (failed.size == 1) one else several(failed.size), first, retry?.let { { it(failed) } }))
    }

    fun archive(ids: List<String>) {
        if (ids.isEmpty()) return
        select(null)
        viewModelScope.launch {
            val r = actions.archive(ids, true)
            repo.call { refreshShell() }
            data.settled()
            data.archived()
            if (r.done.isNotEmpty()) {
                offerUndo(UndoKind.Archived, r.done.associateWith { null })
                closeThreads(r.done)
            }
            report(r.failures, "Could not archive thread", { "Could not archive $it threads" }, ::archive)
        }
    }

    fun unarchive(ids: List<String>) {
        viewModelScope.launch { restore(ids) }
    }

    private suspend fun restore(ids: List<String>) {
        val r = actions.archive(ids, false)
        repo.call { refreshShell() }
        data.settled()
        data.archived()
        report(r.failures, "Could not restore thread", { "Could not restore $it threads" }, null)
    }

    fun delete(ids: List<String>) {
        if (ids.isEmpty()) return
        select(null)
        viewModelScope.launch {
            val failures = actions.delete(ids)
            repo.call { refreshShell() }
            data.settled()
            data.archived()
            val done = ids - failures.keys
            if (done.isNotEmpty()) {
                closeThreads(done)
                _events.send(ChatsEvent.Success(if (done.size == 1) "Chat deleted" else "Deleted ${done.size} chats"))
            }
            report(failures, "Could not delete thread", { "Could not delete $it threads" }, ::delete)
        }
    }

    fun regenerateTitles(ids: List<String>) {
        select(null)
        viewModelScope.launch {
            val r = actions.regenerateTitles(ids)
            repo.call { refreshShell() }
            report(r.failures, "Could not regenerate title", { "Could not regenerate $it titles" }, null)
        }
    }

    // Groups

    private fun membersOf(group: String): List<String> = repo.shell.value?.activeThreads.orEmpty().filter { it.groupName?.trim() == group }.map { it.id }

    fun setGroup(ids: List<String>, name: String) {
        if (ids.isEmpty()) return
        viewModelScope.launch {
            val failures = actions.group(ids, name)
            repo.call { refreshShell() }
            val first = failures.values.minOrNull() ?: return@launch
            val title = when (failures.size) { ids.size -> "Could not update group"; 1 -> "1 thread could not be updated"; else -> "${failures.size} threads could not be updated" }
            _events.send(ChatsEvent.Failure(title, first))
        }
    }

    fun renameGroup(old: String, typed: String) = groupName(typed)?.let { setGroup(membersOf(old), it) }
    fun ungroup(name: String) = setGroup(membersOf(name), "")

    /** The name of a group that exists joins it, whatever its case. */
    fun newGroup(threadId: String, typed: String) {
        val wanted = groupName(typed) ?: return
        val name = state.value.list?.groupNames?.firstOrNull { it.equals(wanted, ignoreCase = true) } ?: wanted
        if (state.value.thread(threadId)?.groupName?.trim() != name) setGroup(listOf(threadId), name)
    }

    private fun groupName(typed: String): String? = typed.trim().takeIf { it.isNotEmpty() && it != "subagents" }

    // Organize

    fun pinnedStep(id: String, up: Boolean): List<String>? = pinnedOrderAfterStep(state.value.shell?.activeThreads.orEmpty(), id, up)

    fun reorderPinned(order: List<String>) {
        viewModelScope.launch {
            val refused = actions.reorderPinned(order)
            repo.call { refreshShell() }
            if (refused != null) _events.send(ChatsEvent.Failure("Could not move thread", "The environment did not accept the new order."))
        }
    }

    fun canBecomeProject(t: ThreadView): Boolean =
        !t.worktreePath.isNullOrEmpty() && state.value.shell?.projects.orEmpty().none { it.rootPath == t.worktreePath }

    fun turnIntoProject(id: String) {
        viewModelScope.launch {
            val failure = actions.turnIntoProject(id)
            repo.call { refreshShell() }
            failure?.let { _events.send(ChatsEvent.Failure("Could not turn thread into project", it)) }
        }
    }

    fun autoSettle(id: String, never: Boolean): Unit = write(listOf(id), null, "Could not change auto-settle", { "Could not change auto-settle" }, { autoSettle(id, never) }) { actions.autoSettle(id, never) }

    fun excludeFromBackup(id: String, excluded: Boolean) {
        viewModelScope.launch {
            if (!actions.excludeFromBackup(id, excluded)) _events.send(ChatsEvent.Failure("Could not change the backup", "An error occurred."))
            data.backup()
        }
    }

    // Undo

    private fun offerUndo(kind: UndoKind, threads: Map<String, Long?>) {
        val notice = UndoNotice(++undoId, kind, threads)
        local.update { it.copy(undo = notice) }
        undoJob?.cancel()
        undoJob = viewModelScope.launch {
            delay(UNDO_MS)
            local.update { if (it.undo?.id == notice.id) it.copy(undo = null) else it }
        }
    }

    fun undo() {
        val notice = local.value.undo ?: return
        undoJob?.cancel()
        local.update { it.copy(undo = null) }
        viewModelScope.launch {
            val ids = notice.threads.keys.toList()
            if (notice.kind == UndoKind.Archived) return@launch restore(ids)
            val failures = when (notice.kind) {
                UndoKind.Settled -> actions.settle(ids, false)
                UndoKind.Snoozed -> actions.snooze(notice.threads)
                else -> actions.pin(ids, true)
            }
            repo.call { refreshShell() }
            data.settled()
            report(failures, "Could not restore thread", { "Could not restore $it threads" }, null)
        }
    }

    companion object {
        const val PRESSURE_EVERY_MS = 20_000L; const val SEARCH_PAUSE_MS = 250L
        const val UNDO_MS = 8_000L
        private val SHELVES = listOf(ChatKeys.SHELF_WORKING, ChatKeys.SHELF_SNOOZED, ChatKeys.SHELF_SETTLED)
    }
}
