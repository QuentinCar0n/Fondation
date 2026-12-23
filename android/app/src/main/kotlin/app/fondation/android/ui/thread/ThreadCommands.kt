package app.fondation.android.ui.thread

import app.fondation.android.R
import app.fondation.android.data.CommandOutput
import app.fondation.android.data.ThreadRemote
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.TimelineFailure
import uniffi.fondation_client_core.TimelineUserMessage
import uniffi.fondation_client_core.coordinatorConfirmation

/**
 * What the rows and the menu of a thread ask of the machine. A refusal always shows: in an alert,
 * with "Retry" when it makes sense.
 */
class ThreadCommands(private val threadId: String, private val remote: ThreadRemote, private val scope: CoroutineScope, private val title: () -> String) {
    private val _alert = MutableStateFlow<ThreadAlert?>(null)
    val alert: StateFlow<ThreadAlert?> = _alert.asStateFlow()
    private val _events = Channel<ThreadEvent>(Channel.BUFFERED)
    val events: Flow<ThreadEvent> = _events.receiveAsFlow()
    private val outputs = ConcurrentHashMap<String, MutableStateFlow<CommandOutput>>()

    fun dismissAlert() { _alert.value = null }
    fun show(alert: ThreadAlert) { _alert.value = alert }
    fun tell(event: ThreadEvent) { _events.trySend(event) }

    private fun failed(title: Int, reason: String?, retry: (() -> Unit)? = null) =
        show(ThreadAlert(UiText.of(title), reason?.let { UiText.Raw(it) }, retry))

    private fun run(title: Int, done: Int? = null, retry: (() -> Unit)? = null, command: suspend () -> String?) = scope.launch {
        val refusal = command()
        if (refusal != null) failed(title, refusal, retry) else done?.let { tell(ThreadEvent.Done(UiText.of(it))) }
    }

    // The menu.

    fun rename(name: String) {
        val clean = name.trim()
        if (clean.isNotEmpty()) run(R.string.thread_update_failed) { remote.rename(threadId, clean) }
    }

    fun pin(pinned: Boolean) = run(R.string.thread_update_failed) { remote.pin(threadId, pinned) }

    fun coordinator(on: Boolean) = scope.launch {
        val refusal = remote.coordinator(threadId, on)
        if (refusal != null) failed(R.string.coordinator_failed, refusal) else tell(ThreadEvent.Done(UiText.Raw(coordinatorConfirmation(on))))
    }

    fun archive() = run(R.string.archive_failed, R.string.chat_archived) { remote.archive(threadId, true) }

    fun delete(): Unit = scope.launch {
        val refusal = remote.delete(threadId)
        if (refusal != null) failed(R.string.delete_failed, refusal, ::delete)
        else { tell(ThreadEvent.Done(UiText.of(R.string.chat_deleted))); tell(ThreadEvent.Close) }
    }.let { }

    // The end of the list.

    /** Null when the thread is back in the list, else the reason. */
    suspend fun unarchive(): String? = remote.archive(threadId, false)
    suspend fun unsettle() { remote.settle(threadId, false)?.let { failed(R.string.thread_update_failed, it) } }
    suspend fun wake() { remote.wake(threadId)?.let { failed(R.string.thread_update_failed, it) } }

    // The rows.

    fun fork(upTo: ULong) = scope.launch {
        val id = remote.fork(threadId, upTo, title())
        if (id == null) show(ThreadAlert(UiText.of(R.string.fork_unconfirmed), UiText.of(R.string.fork_unconfirmed_detail)))
        else tell(ThreadEvent.Replace(id))
    }

    /** [send]: an older machine cannot run the turn again, the message goes once more. */
    fun retry(failure: TimelineFailure, send: (String) -> Unit) = scope.launch {
        val retry = failure.retry ?: return@launch
        if (retry.resumes) { remote.resumeAfterRestart(threadId)?.let { failed(R.string.retry_stopped, it) }; return@launch }
        when (val r = remote.retryTurn(threadId)) {
            ThreadRemote.Retry.Started -> Unit
            ThreadRemote.Retry.Unsupported -> send(retry.text)
            is ThreadRemote.Retry.Refused -> r.reason?.let { failed(R.string.retry_stopped, it) }
        }
    }

    fun rollback(checkpointId: String) = run(R.string.restore_failed) { remote.rollback(threadId, checkpointId) }
    fun promoteSubagent(id: String) = run(R.string.promote_failed) { remote.promoteSubagent(id) }

    fun editFromHere(ordinal: ULong, message: TimelineUserMessage, revertFiles: Boolean, restore: (TimelineUserMessage) -> Unit) = scope.launch {
        val (result, refusal) = remote.editFromHere(threadId, ordinal, revertFiles)
        if (result == null) failed(R.string.edit_from_here_failed, refusal) else restore(message)
    }

    /** The output of a command. Asked again at each opening of its row until the machine gives it. */
    fun output(commandId: String): StateFlow<CommandOutput> {
        val flow = outputs.computeIfAbsent(commandId) { MutableStateFlow(CommandOutput()) }
        if (flow.value.output.isNullOrEmpty()) scope.launch { flow.value = remote.commandOutput(commandId) }
        return flow.asStateFlow()
    }

    // The worktree.

    /** Reads the setup while it runs, or while a new thread waits for its folder. */
    suspend fun followWorktree(waiting: () -> Boolean, onSetup: (String?) -> Unit) {
        var waits = 0
        while (true) {
            val json = remote.worktreeSetup(threadId)
            onSetup(json)
            val running = json != null && uniffi.fondation_client_core.worktreeSetup(json)?.phase == "running"
            if (!running && !(json == null && waiting() && waits < 10)) return
            waits++
            delay(500)
        }
    }

    fun cancelSetup() = run(R.string.stop_failed) { remote.cancelRun(threadId) }
    fun workLocally() = run(R.string.work_locally_failed) { remote.workLocally(threadId) }
}
