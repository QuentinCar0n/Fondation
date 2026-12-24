package app.fondation.android.data

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.NewThread
import uniffi.fondation_client_core.OutgoingTurn
import uniffi.fondation_client_core.QueuedTask
import uniffi.fondation_client_core.StateException
import uniffi.fondation_client_core.ThreadDraft
import uniffi.fondation_client_core.dropQueuedTask
import uniffi.fondation_client_core.newThreadDraftId
import uniffi.fondation_client_core.pendingTaskTitle
import uniffi.fondation_client_core.queueTask
import uniffi.fondation_client_core.queuedTaskAnswered
import uniffi.fondation_client_core.queuedTaskThread
import uniffi.fondation_client_core.queuedTaskTurn
import uniffi.fondation_client_core.queuedTasks
import uniffi.fondation_client_core.saveThreadDraft
import uniffi.fondation_client_core.threadDraft
import uniffi.fondation_client_core.threadsWithDraft

/** A row of "Unsent". [task] null: a draft that was not sent. */
data class UnsentTask(val title: String, val projectId: String?, val task: QueuedTask? = null) {
    val key: String get() = task?.id ?: "draft:${projectId ?: "none"}"
}

/** The new chats that are not on the machine: drafts, and those that leave when it answers. */
class TaskQueue(private val repo: FondationRepository, private val settings: Deferred<SettingsStore>, private val scope: CoroutineScope, private val deliver: suspend (OutgoingTurn) -> Unit, private val retryMs: Long = 5_000) {
    private val reading = Mutex()
    private val _unsent = MutableStateFlow<List<UnsentTask>>(emptyList())
    val unsent: StateFlow<List<UnsentTask>> = _unsent.asStateFlow()

    fun start() = scope.launch {
        combine(repo.connection, repo.chosen) { c, machine -> machine.takeIf { c == ConnectionState.ONLINE } to machine }.distinctUntilChanged().collectLatest { (online, _) ->
            refresh()
            while (online != null) {
                if (!flush(online)) return@collectLatest
                delay(retryMs)
            }
        }
    }

    /** One at a time: a slow read never puts back what a newer one took away. */
    suspend fun refresh() = reading.withLock {
        val state = settings.await().state
        val base = newThreadDraftId()
        val drafts = threadsWithDraft(state).filter { it == base || it.startsWith("$base:") }.map { id ->
            UnsentTask(pendingTaskTitle(threadDraft(state, id)?.text.orEmpty()), id.removePrefix(base).removePrefix(":").ifEmpty { null })
        }
        val waiting = repo.chosen.value?.let { queuedTasks(state, it) }.orEmpty().map { UnsentTask(it.title, it.projectId, it) }
        _unsent.value = waiting + drafts
    }

    /** Kept on the disk; it goes by itself. False: it could not be saved, the text stays where it was. */
    suspend fun queue(new: NewThread, turn: OutgoingTurn): Boolean {
        val machine = repo.chosen.value ?: return false
        return try {
            queueTask(settings.await().state, machine, new, turn, System.currentTimeMillis())
            refresh()
            true
        } catch (_: StateException) { false }
    }

    suspend fun drop(t: UnsentTask) {
        val state = settings.await().state
        val task = t.task
        runCatching { if (task != null) dropQueuedTask(state, task.id) else saveThreadDraft(state, draftId(t.projectId), ThreadDraft("", emptyList())) }
        refresh()
    }

    /** A chat that waits becomes a draft again: its text is the caller's to show. */
    suspend fun takeBack(t: QueuedTask): String { drop(UnsentTask(t.title, t.projectId, t)); return t.text }

    /** Tries each one once. False: nothing waits any more. */
    private suspend fun flush(machine: String): Boolean {
        val state = settings.await().state
        // The oldest first, as they were written.
        for (t in queuedTasks(state, machine).reversed().filter { it.refused == null }) {
            val made = repo.call { createThreadWith(queuedTaskThread(t)) }.getOrNull() ?: continue
            val there = runCatching { queuedTaskAnswered(state, t.id, made.status, made.failure) }.getOrDefault(false)
            if (!there) continue
            // From here the outbox of the messages has it: on the disk, sent once.
            if (runCatching { deliver(queuedTaskTurn(t)) }.isSuccess) runCatching { dropQueuedTask(state, t.id) }
            repo.call { refreshShell() }
        }
        refresh()
        return _unsent.value.any { it.task != null && it.task.refused == null }
    }

    companion object {
        fun draftId(projectId: String?): String = if (projectId == null) newThreadDraftId() else "${newThreadDraftId()}:$projectId"
    }
}
