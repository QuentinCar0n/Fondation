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
import app.fondation.android.ui.composer.DraftContent
import app.fondation.android.ui.composer.MessageDraft
import app.fondation.android.ui.composer.ModelPlan
import app.fondation.android.ui.shell.PendingInsert
import java.util.UUID
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.HomeChat
import uniffi.fondation_client_core.NewThread
import uniffi.fondation_client_core.OutgoingTurn
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.homeContinueChat
import uniffi.fondation_client_core.homeRecentChats
import uniffi.fondation_client_core.knownNoProject
import uniffi.fondation_client_core.noProjectId

data class HomeState(
    val projects: List<ProjectView> = emptyList(),
    /** Null: a chat without a project. */
    val project: ProjectView? = null,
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

/** Most recent chats the page has room for. */
private const val RECENTS = 5

/** What the new chat needs of the composer: the draft of a project, its model, and the way out of a message. */
class ChatWriting(
    val draft: (projectId: String?) -> MessageDraft, val plan: (ProjectView?, picked: Boolean) -> ModelPlan,
    /** Takes the first message of a chat: it is on the disk, it leaves even when this page is gone. */
    val deliver: (OutgoingTurn) -> Unit,
)

class HomeViewModel(private val repo: FondationRepository, private val api: DaemonApi, private val place: NewChatPlace, private val tasks: TaskQueue, private val writing: ChatWriting) : ViewModel() {
    private data class Local(
        val selected: String? = null, val sending: Boolean = false, val error: UiError? = null, val notice: String? = null, val startFailure: String? = null,
        val notQueued: Boolean = false, val queued: Boolean = false,
    )

    private val local = MutableStateFlow(Local())

    /** The ids of the chat being made, kept while the message is the same: a retry never makes a second one. */
    private var ids: Triple<DraftContent, String, String>? = null

    // Buffered channel: an id emitted while nothing collects (screen stopped) is delivered later.
    private val _openThread = Channel<String>(Channel.BUFFERED)
    val openThread: Flow<String> = _openThread.receiveAsFlow()

    val state: StateFlow<HomeState> = combine(repo.shell, repo.connection, local) { shell, c, l -> homeState(shell, l, c == ConnectionState.ONLINE) }
        .stateIn(viewModelScope, SharingStarted.Eagerly, HomeState())

    /** The unsent message of the project on screen. */
    val draft: StateFlow<MessageDraft> = local.map { it.selected }.distinctUntilChanged().map(writing.draft).stateIn(viewModelScope, SharingStarted.Eagerly, writing.draft(null))

    init {
        // The branches and the clone are those of the project on screen, also once the machine names it.
        viewModelScope.launch { state.collect { place.choose(it.selectedProjectId) } }
    }

    private fun homeState(shell: ShellView?, l: Local, online: Boolean): HomeState {
        val projects = shell?.projects.orEmpty().filter { !it.isNoProject }
        val threads = shell?.activeThreads.orEmpty()
        return HomeState(
            projects, projects.firstOrNull { it.id == l.selected }, l.sending, l.error, l.notice,
            homeRecentChats(threads, emptyList(), emptyList(), RECENTS.toUInt()), homeContinueChat(threads, online), l.startFailure, l.notQueued, l.queued && !online,
        )
    }

    /** What is written goes to the project chosen last. */
    fun onProject(id: String?) {
        val before = local.value.selected
        if (id != before) {
            val from = writing.draft(before)
            val content = from.content()
            if (!content.isEmpty) {
                val to = writing.draft(id)
                to.giveBack(content.text, content.files)
                content.contexts.forEach { c -> c.record?.let(to.contexts::add) }
                from.clear(content)
            }
        }
        local.update { it.copy(selected = id, error = null) }
        place.choose(id)
    }

    /** The shell starts a new chat: its project, unless something waits here to be sent. */
    fun freshDraft(projectId: String?) {
        if (projectId != null && writing.draft(local.value.selected).content().isEmpty) onProject(projectId)
    }

    /** A text from a link or a share goes in the draft. The user reads it and sends it. */
    fun insert(text: PendingInsert) {
        text.projectId?.let(::onProject)
        val draft = writing.draft(local.value.selected)
        draft.set(if (draft.text.value.isBlank()) text.text else draft.text.value.trimEnd() + "\n\n" + text.text)
        local.update { it.copy(notice = text.notice) }
    }

    fun startFailureSeen() = local.update { it.copy(startFailure = null) }
    fun notQueuedSeen() = local.update { it.copy(notQueued = false) }
    fun edited() = local.update { if (it.error == null && !it.queued) it else it.copy(error = null, queued = false) }

    fun send() {
        val at = place.state.value
        val draft = writing.draft(local.value.selected)
        val content = draft.content()
        // The button is off for these; the keyboard may still ask.
        if (content.isEmpty || local.value.sending || at.clone != null) return
        val branches = at.takeIf { it.draft.worktree && it.hasBranches }?.branches()
        if (branches?.needsBranch == true) return
        local.update { it.copy(sending = true, error = null, queued = false) }
        viewModelScope.launch {
            val project = at.project
            val plan = writing.plan(project, draft.picked.value)
            val mode = draft.mode.value ?: project?.defaultRuntimeMode?.ifBlank { null } ?: "auto"
            val text = listOfNotNull(draft.contexts.links().ifEmpty { null }, content.text.trim().ifEmpty { null }).joinToString("\n\n")
            val turn = OutgoingTurn("", text, content.files, plan.target.provider, plan.target.model, mode, null, plan.options, null, null, null)
            val new = NewThread(project?.id ?: NO_PROJECT_ID, titleOf(content), plan.target.provider, plan.target.model, mode, null, branches != null, branches?.baseBranch, false, null, null, null)
            // Away: the chat waits on the phone and leaves by itself. The list shows it under "Unsent".
            if (repo.connection.value != ConnectionState.ONLINE) return@launch wait(draft, content, new, turn)
            val id = if (project != null) project.id else withoutProject() ?: return@launch local.update { it.copy(sending = false) }
            val thread = create(content, new.copy(projectId = id)) ?: return@launch local.update { it.copy(sending = false) }
            ids = null
            draft.clear(content)
            draft.mode.value = null
            local.update { it.copy(sending = false, error = null, notice = null) }
            writing.deliver(turn.copy(threadId = thread))
            _openThread.send(thread)
        }
    }

    private fun titleOf(c: DraftContent): String = (c.text.lineSequence().map(String::trim).firstOrNull { it.isNotEmpty() } ?: c.files.firstOrNull()?.filename ?: "New chat").take(TITLE)

    /** Files are on the machine: a message that holds one cannot wait for it. */
    private suspend fun wait(draft: MessageDraft, content: DraftContent, new: NewThread, turn: OutgoingTurn) {
        if (content.files.isNotEmpty()) return local.update { it.copy(sending = false, error = UiError.Network) }
        val kept = tasks.queue(new, turn)
        if (kept) draft.clear(content)
        local.update { it.copy(sending = false, notice = if (kept) null else it.notice, notQueued = !kept, queued = kept) }
    }

    private suspend fun create(content: DraftContent, new: NewThread): String? {
        val (_, thread, key) = ids?.takeIf { it.first == content } ?: Triple(content, "thr_" + UUID.randomUUID().toString().replace("-", ""), UUID.randomUUID().toString()).also { ids = it }
        val made = repo.call { createThreadWith(new.copy(threadId = thread, idempotencyKey = key)) }.getOrElse { failed(it); return null }
        if (made == null || made.failure != null) {
            failed(UiException(if (made?.status?.toInt() == 0) UiError.Network else UiError.Other(made?.failure ?: "The app is closing.")))
            return null
        }
        return made.threadId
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
