package app.fondation.android.ui.home

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.TaskQueue
import app.fondation.android.data.UiError
import app.fondation.android.data.UiException
import app.fondation.android.data.uiError
import app.fondation.android.ui.components.NO_PROJECT_ID
import app.fondation.android.ui.shell.PendingInsert
import java.util.UUID
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.HomeChat
import uniffi.fondation_client_core.NewThread
import uniffi.fondation_client_core.NewThreadResult
import uniffi.fondation_client_core.OutgoingTurn
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SendOptions
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.TurnOptions
import uniffi.fondation_client_core.homeContinueChat
import uniffi.fondation_client_core.homeRecentChats
import uniffi.fondation_client_core.knownNoProject
import uniffi.fondation_client_core.noProjectId

data class HomeState(
    val projects: List<ProjectView> = emptyList(),
    /** Null: a chat without a project. */
    val project: ProjectView? = null,
    val draft: String = "",
    val sending: Boolean = false,
    val error: UiError? = null,
    /** Said above the composer about a text that came from a link. */
    val notice: String? = null,
    val recents: List<HomeChat> = emptyList(),
    /** The chat of the line "Continue". */
    val goOn: HomeChat? = null,
    /** Why the machine has no folder for chats without a project. */
    val startFailure: String? = null,
    /** The machine is away and the phone could not keep the message: it is still in the field. */
    val notQueued: Boolean = false,
    /** The last message waits for the machine. */
    val queued: Boolean = false,
) {
    val selectedProjectId: String? get() = project?.id
}

/**
 * Provider instance used for new conversations. `ShellView` does not expose the daemon's default
 * instance, so this is the protocol default (`default_provider` in fondation-protocol).
 */
internal const val DEFAULT_PROVIDER_INSTANCE_ID = "claude-default"

/** Most recent chats the page has room for. */
private const val RECENTS = 5

class HomeViewModel(private val repo: FondationRepository, private val api: DaemonApi, private val place: NewChatPlace, private val tasks: TaskQueue) : ViewModel() {
    private data class Local(
        val selected: String? = null, val draft: String = "", val sending: Boolean = false, val error: UiError? = null, val notice: String? = null, val startFailure: String? = null,
        val notQueued: Boolean = false, val queued: Boolean = false,
    )

    private val local = MutableStateFlow(Local())

    // Kept while the draft is unchanged, so a retry or a double tap is one message on the daemon.
    private var idempotencyKey: String? = null
    /** The thread already made for this draft: only its message failed. */
    private var made: NewThreadResult? = null

    // Buffered channel: an id emitted while nothing collects (screen stopped) is delivered later.
    private val _openThread = Channel<String>(Channel.BUFFERED)
    val openThread: Flow<String> = _openThread.receiveAsFlow()

    val state: StateFlow<HomeState> = combine(repo.shell, repo.connection, local) { shell, c, l -> homeState(shell, l, c == ConnectionState.ONLINE) }
        .stateIn(viewModelScope, SharingStarted.Eagerly, HomeState())

    init {
        // The branches and the clone are those of the project on screen, also once the machine names it.
        viewModelScope.launch { state.collect { place.choose(it.selectedProjectId) } }
    }

    private fun homeState(shell: ShellView?, l: Local, online: Boolean): HomeState {
        val projects = shell?.projects.orEmpty().filter { !it.isNoProject }
        val threads = shell?.activeThreads.orEmpty()
        return HomeState(
            projects, projects.firstOrNull { it.id == l.selected }, l.draft, l.sending, l.error, l.notice,
            homeRecentChats(threads, emptyList(), emptyList(), RECENTS.toUInt()), homeContinueChat(threads, online), l.startFailure, l.notQueued, l.queued && !online,
        )
    }

    private fun renew() { idempotencyKey = null; made = null }

    fun onDraft(text: String) {
        if (text != local.value.draft) renew()
        local.update { it.copy(draft = text, error = null, queued = it.queued && text.isEmpty()) }
    }

    /** The text stays: it goes to the project chosen last. */
    fun onProject(id: String?) {
        if (id != local.value.selected) renew()
        local.update { it.copy(selected = id, error = null) }
        place.choose(id)
    }

    /** The shell starts a new chat: its project, unless a text waits here to be sent. */
    fun freshDraft(projectId: String?) {
        if (projectId != null && local.value.draft.isBlank()) onProject(projectId)
    }

    /** A text from a link or a share goes in the draft. The user reads it and sends it. */
    fun insert(text: PendingInsert) {
        val draft = local.value.draft
        onDraft(if (draft.isBlank()) text.text else draft.trimEnd() + "\n\n" + text.text)
        text.projectId?.let(::onProject)
        local.update { it.copy(notice = text.notice) }
    }

    fun startFailureSeen() = local.update { it.copy(startFailure = null) }

    fun send() {
        val l = local.value
        val text = l.draft.trim()
        val at = place.state.value
        // The button is off for these; the keyboard may still ask.
        if (text.isEmpty() || l.sending || at.clone != null) return
        val branches = at.takeIf { it.draft.worktree && it.hasBranches }?.branches()
        if (branches?.needsBranch == true) return
        val key = idempotencyKey ?: UUID.randomUUID().toString().also { idempotencyKey = it }
        local.update { it.copy(sending = true, error = null) }
        viewModelScope.launch {
            // Away: the chat waits on the phone and leaves by itself. The list shows it under "Unsent".
            if (repo.connection.value != ConnectionState.ONLINE) return@launch wait(l, at.project?.id, branches?.baseBranch, branches != null, text)
            val project = at.project?.id ?: withoutProject()
            val opened = when {
                project == null -> null
                branches == null -> create(project, text, key)
                else -> createInWorktree(project, text, key, branches.baseBranch)
            }
            if (opened == null) return@launch local.update { it.copy(sending = false) }
            renew()
            // Keep text typed while the request was in flight.
            local.update { it.copy(draft = if (it.draft == l.draft) "" else it.draft, sending = false, error = null, notice = null) }
            _openThread.send(opened)
        }
    }

    private suspend fun wait(l: Local, project: String?, base: String?, worktree: Boolean, text: String) {
        val new = NewThread(project ?: NO_PROJECT_ID, "", null, null, null, null, worktree, base, false, null, null, null)
        val kept = tasks.queue(new, OutgoingTurn("", text, emptyList(), null, null, null, null, TurnOptions(null, null, null, null, null), null, null))
        if (kept) renew()
        local.update { it.copy(draft = if (kept && it.draft == l.draft) "" else it.draft, sending = false, notice = if (kept) null else it.notice, notQueued = !kept, queued = kept) }
    }

    fun notQueuedSeen() = local.update { it.copy(notQueued = false) }

    private suspend fun create(project: String, text: String, key: String): String? =
        repo.call { createThread(project, DEFAULT_PROVIDER_INSTANCE_ID, text, null, SendOptions(idempotencyKey = key)) }.fold({ it.threadId }) { e ->
            // The thread is there, its message is not: the thread says so.
            (e.uiError as? UiError.PartialCreate)?.threadId ?: null.also { failed(e) }
        }

    private suspend fun createInWorktree(project: String, text: String, key: String, base: String?): String? {
        val thread = made ?: repo.call {
            createThreadWith(NewThread(project, text.lineSequence().first().take(TITLE), null, null, null, null, true, base, false, null, null, key))
        }.getOrElse { failed(it); return null }
        if (thread == null || thread.failure != null) { failed(UiException(UiError.Other(thread?.failure ?: "The app is closing."))); return null }
        made = thread
        return repo.call { sendMessage(thread.threadId, text, SendOptions(idempotencyKey = "$key-turn")) }.fold({ thread.threadId }) { failed(it); null }
    }

    private fun failed(e: Throwable) = local.update { it.copy(error = e.uiError) }

    /** The project of the chats without one. The machine makes it on demand; asked twice before giving up. */
    private suspend fun withoutProject(): String? {
        repo.shell.value?.projects?.map { it.id }?.let(::knownNoProject)?.let { return it }
        var answer = api.post("/api/shell/no-project")
        if (answer.isFailure) { kotlinx.coroutines.delay(RETRY_MS); answer = api.post("/api/shell/no-project") }
        answer.getOrNull()?.let { a -> noProjectId(a.status.toUShort(), a.body) }?.let { id -> repo.call { refreshShell() }; return id }
        val machine = repo.shell.value?.environmentName?.ifBlank { null } ?: "The machine"
        val why = answer.fold(
            { it.body.trim().ifEmpty { "The folder for threads without a project could not be created (HTTP ${it.status})." } },
            { "$machine could not be reached. Check that it is online, then try again." },
        )
        local.update { it.copy(startFailure = why) }
        return null
    }

    private companion object { const val RETRY_MS = 1_500L; const val TITLE = 80 }
}
