package app.fondation.android.ui.thread

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import app.fondation.android.data.uiError
import java.util.UUID
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.SendOptions
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind

const val THREAD_ID_KEY = "threadId"
const val BUSY_MESSAGE = "This thread is busy. Try again when the turn ends."

private val RUNNING_STATUSES = setOf("starting", "running", "awaiting_input", "compacting", "awaiting_checkpoint")

/** True while the daemon is working on the thread (a turn can be interrupted). */
fun isRunningStatus(status: String?): Boolean = status in RUNNING_STATUSES

/** Approval and question cards are live only when pending and confirmed by the daemon (not from the cache). */
fun TimelineItemView.isActionable(): Boolean = !cached && when (val k = kind) {
    is TimelineKind.Approval -> k.pending
    is TimelineKind.Question -> k.pending
    else -> false
}

data class ThreadState(
    val items: List<TimelineItemView> = emptyList(),
    val running: Boolean = false,
    val draft: String = "",
    val sending: Boolean = false,
    val error: UiError? = null,
    val title: String = "",
    /** Request ids whose answer is being sent. */
    val answering: Set<String> = emptySet(),
    /** Under the title: the project, else the machine. */
    val project: String? = null,
    val machine: String? = null,
    /** Neither the machine nor the cache named the thread yet. */
    val titleLoading: Boolean = false,
)

class ThreadViewModel(private val repo: FondationRepository, savedState: SavedStateHandle) : ViewModel() {
    private data class Local(
        val draft: String = "",
        val sending: Boolean = false,
        val error: UiError? = null,
        val answering: Set<String> = emptySet(),
    )

    val connection: StateFlow<ConnectionState> = repo.connection

    val threadId: String = requireNotNull(savedState.get<String>(THREAD_ID_KEY)) { "missing threadId" }

    private val local = MutableStateFlow(Local())
    private val timeline = repo.timeline(threadId)

    // Kept while the draft is unchanged, so a retry or a double tap is one message on the daemon.
    private var idempotencyKey: String? = null

    val state: StateFlow<ThreadState> = combine(timeline, repo.shell, local) { items, shell, l ->
        val thread = shell?.activeThreads?.firstOrNull { it.id == threadId }
        ThreadState(
            items, isRunningStatus(thread?.status), l.draft, l.sending, l.error, thread?.title.orEmpty(), l.answering,
            project = shell?.projects?.firstOrNull { it.id == thread?.projectId }?.name,
            machine = shell?.environmentName?.ifBlank { null },
            titleLoading = thread == null,
        )
    }.stateIn(viewModelScope, SharingStarted.Eagerly, ThreadState())

    init {
        // Opened now, and again each time the connection comes back online: a cold start from a
        // notification opens the screen before the attach ends, and a reconnect may need it too.
        viewModelScope.launch {
            var first = true
            repo.connection.collect { c ->
                if (first || c == ConnectionState.ONLINE) open(reportFailure = c == ConnectionState.ONLINE)
                first = false
            }
        }
    }

    private var openError: UiError? = null

    /** A failure is shown only when online: offline, the connection label already says why. */
    private suspend fun open(reportFailure: Boolean) {
        val e = repo.openThread(threadId).exceptionOrNull()
        if (e == null) {
            // Clears only the error this call set, not a send or answer failure shown since.
            if (openError != null && local.value.error == openError) local.value = local.value.copy(error = null)
            openError = null
        } else if (reportFailure) {
            openError = e.uiError
            local.value = local.value.copy(error = openError)
        }
    }

    fun onDraft(text: String) {
        if (text != local.value.draft) idempotencyKey = null
        local.value = local.value.copy(draft = text, error = null)
    }

    /** Adds a text that comes from elsewhere (a link, a quote) after the draft. Nothing is sent. */
    fun insert(text: String) {
        val draft = local.value.draft
        onDraft(if (draft.isBlank()) text else draft.trimEnd() + "\n\n" + text)
    }

    fun send() {
        val l = local.value
        val sentDraft = l.draft
        val text = sentDraft.trim()
        if (text.isEmpty() || l.sending) return
        val key = idempotencyKey ?: UUID.randomUUID().toString().also { idempotencyKey = it }
        local.value = l.copy(sending = true, error = null)
        viewModelScope.launch {
            val result = repo.call { sendMessage(threadId, text, SendOptions(idempotencyKey = key)) }
            if (result.isSuccess) {
                idempotencyKey = null
                // Keep text typed while the request was in flight.
                val draft = local.value.draft.takeIf { it != sentDraft }.orEmpty()
                local.value = local.value.copy(draft = draft, sending = false, error = null)
            } else {
                local.value = local.value.copy(sending = false, error = result.exceptionOrNull()?.uiError)
            }
        }
    }

    fun stop() {
        viewModelScope.launch { report(repo.call { interrupt(threadId) }.exceptionOrNull()) }
    }

    fun approve(requestId: String, approve: Boolean) = answerOnce(requestId) { answerApproval(threadId, requestId, approve) }

    fun answer(requestId: String, text: String) {
        if (text.isBlank()) return
        answerOnce(requestId) { answerQuestion(threadId, requestId, text) }
    }

    private fun answerOnce(requestId: String, block: suspend app.fondation.android.data.CoreClient.() -> Unit) {
        val live = state.value.items.any { it.isActionable() && it.requestId() == requestId }
        if (!live || requestId in local.value.answering) return
        local.value = local.value.copy(answering = local.value.answering + requestId, error = null)
        viewModelScope.launch {
            val failure = repo.call(block).exceptionOrNull()
            // Released when the call returns: a failure, or a card that stays pending, can be answered again.
            local.value = local.value.copy(answering = local.value.answering - requestId)
            report(failure)
        }
    }

    private fun report(e: Throwable?) {
        if (e != null) local.value = local.value.copy(error = e.uiError)
    }
}

fun TimelineItemView.requestId(): String? = when (val k = kind) {
    is TimelineKind.Approval -> k.requestId
    is TimelineKind.Question -> k.requestId
    else -> null
}
