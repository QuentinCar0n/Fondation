package app.fondation.android.ui.composer

import app.fondation.android.R
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.MessageQueue
import app.fondation.android.data.ThreadRemote
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.thread.ThreadAlert
import app.fondation.android.ui.thread.ThreadCommands
import app.fondation.android.ui.thread.ThreadEvent
import app.fondation.android.ui.thread.ThreadState
import app.fondation.android.ui.thread.UiText
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.HistoryItem
import uniffi.fondation_client_core.MessageSendOutcome
import uniffi.fondation_client_core.OutboxMessage
import uniffi.fondation_client_core.OutgoingTurn
import uniffi.fondation_client_core.PhoneCommand
import uniffi.fondation_client_core.TargetThread
import uniffi.fondation_client_core.TurnAttachment
import uniffi.fondation_client_core.compactionTokens
import uniffi.fondation_client_core.composerContextInfo
import uniffi.fondation_client_core.isRunWorking
import uniffi.fondation_client_core.newSideChat
import uniffi.fondation_client_core.phoneTypedCommand
import uniffi.fondation_client_core.queueResumeFailure

/** A report to the provider of the thread, and what became of it. */
data class FeedbackNotice(val id: String, val vendor: String, val sentId: String? = null, val failure: UiText? = null) {
    val sending: Boolean get() = sentId == null && failure == null
}

data class ComposerState(
    /** The message left the field and has no bubble yet, or a compaction runs before it. */
    val sending: Boolean = false,
    val resuming: Boolean = false,
    val feedback: List<FeedbackNotice> = emptyList(),
    val limits: LimitsReport? = null,
    /** "/clear" was chosen: the next message starts a fresh session. */
    val fresh: Boolean = false,
    /** "Compact history first" was turned off for the next message. */
    val keepHistory: Boolean = false,
)

/**
 * What the composer of an open thread does: sends, queues while the machine is away, runs its own
 * commands. A message that leaves is in the outbox before the field is empty, so nothing is lost.
 */
class ThreadComposer(
    private val threadId: String, val draft: MessageDraft, private val queue: MessageQueue, val catalog: MachineCatalog, private val prefs: () -> ModelPrefs,
    private val api: DaemonApi, private val repo: FondationRepository, private val remote: ThreadRemote, private val commands: ThreadCommands, private val scope: CoroutineScope,
    private val thread: () -> ThreadState, private val now: () -> Long = System::currentTimeMillis,
) {
    private val _state = MutableStateFlow(ComposerState())
    val state: StateFlow<ComposerState> = _state.asStateFlow()

    init { scope.launch { runCatching { queue.follow(threadId) }; takeRejected() } }

    /** Texts the machine refused while they waited: back in the field, with the reason. */
    suspend fun takeRejected() {
        val refused = runCatching { queue.takeRejected(threadId) }.getOrDefault(emptyList())
        if (refused.isEmpty()) return
        draft.giveBack(refused.joinToString("\n\n") { it.text }, refused.flatMap { it.turn?.attachments.orEmpty() })
        notSent(refused.last().reason)
    }

    private fun notSent(reason: String?) {
        commands.tell(ThreadEvent.Feel(HapticMoment.Failure))
        commands.show(ThreadAlert(UiText.of(R.string.message_not_sent), reason?.ifBlank { null }?.let { UiText.Raw(it) } ?: UiText.of(R.string.an_error_occurred)))
    }

    fun plan(): ModelPlan {
        val t = thread().thread
        val project = repo.shell.value?.projects?.firstOrNull { it.id == t?.projectId }
        return modelPlan(catalog.choices.value, prefs(), t, threadId, draft.picked.value, project?.defaultProviderInstanceId)
    }

    // Send.

    /** [mode]: `queue` or `steer` for this message during a turn; null follows the setting. */
    fun send(mode: String? = null) {
        val content = draft.content()
        val quote = thread().quote
        if (content.isEmpty || _state.value.sending) return
        val typed = phoneTypedCommand(content.text)
        if (typed != null && run(typed.command, typed.argument, content)) return
        val text = listOfNotNull(
            quote?.takeIf { content.text.isNotBlank() }?.link(repo.shell.value?.environment?.environmentId ?: "local", threadId),
            content.contexts.takeIf { it.isNotEmpty() }?.joinToString("\n") { c -> c.record?.let { composerContextInfo(it).link } ?: "[Context: unavailable](fondation-context://v1/${c.contextId})" },
            content.text.trim().ifEmpty { null },
        ).joinToString("\n\n")
        val turn = turn(text, content.files, mode)
        _state.update { it.copy(sending = true) }
        scope.launch {
            try {
                if (repo.connection.value != ConnectionState.ONLINE && content.files.isEmpty() || queue.holds(threadId) && content.files.isEmpty()) {
                    queue.queue(turn)
                    left(content, quote)
                    return@launch
                }
                if (!compactFirst()) return@launch
                if (_state.value.fresh) startFresh()
                left(content, quote)
                commands.tell(ThreadEvent.ScrollToEnd)
                settle(queue.send(turn, target()).let { it.outcome to it.result.failure }, content.text, content.files)
            } catch (e: uniffi.fondation_client_core.StateException) {
                // Not on the disk: the message stays in the field.
                draft.giveBack(if (draft.text.value == content.text) "" else content.text, content.files)
                notSent(e.message)
            } finally {
                _state.update { it.copy(sending = false) }
            }
        }
    }

    private fun left(content: DraftContent, quote: Any?) { draft.clear(content); if (quote != null && thread().quote == quote) onQuoteSent() }
    /** Set by the view model, which holds the quote. */
    var onQuoteSent: () -> Unit = {}
    /** A message was routed during a turn: its label. */
    var onRouted: () -> Unit = {}

    private fun turn(text: String, files: List<TurnAttachment>, mode: String?): OutgoingTurn {
        val plan = plan()
        val t = thread()
        // The mode always goes with the message: left out, one that waits would run as "auto".
        return OutgoingTurn(threadId, text, files, plan.target.provider, plan.target.model, t.runtimeMode, null, plan.options, null, null, mode ?: catalog.choices.value.followUp.takeIf { it == "queue" || it == "steer" })
    }

    private fun target(): TargetThread? = thread().thread?.let { TargetThread(it.providerInstanceId, it.status) }

    private suspend fun settle(result: Pair<MessageSendOutcome, String?>, text: String, files: List<TurnAttachment>) {
        when (result.first) {
            MessageSendOutcome.DELIVERED -> { onRouted(); repo.call { refreshShell() } }
            MessageSendOutcome.REFUSE -> { draft.giveBack(text, files); notSent(result.second) }
            // The bubble says it waits, or offers Retry.
            MessageSendOutcome.QUEUE -> Unit
            MessageSendOutcome.FAIL -> commands.tell(ThreadEvent.Feel(HapticMoment.Failure))
        }
    }

    // The bubbles that wait.

    fun retry(message: OutboxMessage) = scope.launch {
        val sent = queue.retry(threadId, message.id, target()) ?: return@launch
        settle(sent.outcome to sent.result.failure, message.turn.text, message.turn.attachments)
    }
    fun edit(message: OutboxMessage) = scope.launch { queue.take(message.id)?.let { draft.giveBack(it.text, it.attachments); commands.tell(ThreadEvent.FocusComposer) } }
    fun discard(message: OutboxMessage) = scope.launch { queue.take(message.id) }

    // Compaction.

    /** Tokens of history worth a summary before the next message. Null: not offered. Off the main thread. */
    fun compactable(): Long? {
        val t = thread()
        val items = repo.timeline(threadId).value
        val last = items.lastOrNull() ?: return null
        if (isRunWorking(t.thread?.status.orEmpty()) || t.thread?.status == "paused_limit") return null
        val sizes = items.map { i ->
            val d = i.details
            HistoryItem(i.itemType, (listOf(i.text) + listOfNotNull(d?.command, d?.path, d?.title, d?.markdown, d?.summary, d?.query)).distinct().sumOf { it.length }.toULong())
        }
        return compactionTokens(sizes, last.updatedAtMs, now())?.toLong()
    }

    fun setCompacts(on: Boolean) = _state.update { it.copy(keepHistory = !on) }

    /** False: the summary was refused, the message stays in the field. */
    private suspend fun compactFirst(): Boolean {
        if (!prefs().advanced || _state.value.keepHistory || compactable() == null) { _state.update { it.copy(keepHistory = false) }; return true }
        compact()?.let { commands.show(ThreadAlert(UiText.of(R.string.compaction_failed), UiText.Raw(it))); return false }
        repeat(240) {
            delay(250)
            if (it > 2 && !isRunWorking(repo.shell.value?.activeThreads?.firstOrNull { t -> t.id == threadId }?.status.orEmpty())) return true
        }
        return true
    }

    private suspend fun compact(): String? = remote.dispatch("trigger_compaction") { put("thread_id", threadId); put("fork_session_id", "cmp_${UUID.randomUUID().toString().take(8)}") }

    // The commands of the app.

    /** Runs a command of the menu, or a message that is one. False: it goes as a message. */
    fun run(command: PhoneCommand, argument: String, content: DraftContent? = null): Boolean {
        val clear = { content?.let(draft::clear) }
        when (command) {
            PhoneCommand.MODEL -> { clear(); draft.ask(ComposerAction.Model) }
            PhoneCommand.CLEAR -> { clear(); _state.update { it.copy(fresh = true) } }
            PhoneCommand.SETTLE -> { clear(); act(R.string.thread_update_failed) { remote.settle(threadId, true) } }
            PhoneCommand.COMPACT -> { clear(); act(R.string.compaction_failed) { compact() } }
            PhoneCommand.FORK -> { clear(); forkAll() }
            PhoneCommand.USAGE_LIMITS -> { clear(); openLimits() }
            PhoneCommand.FEEDBACK -> { if (argument.isEmpty()) return true; clear(); sendFeedback(argument) }
            PhoneCommand.SIDE, PhoneCommand.BTW -> { if (argument.isEmpty() && content?.files.isNullOrEmpty()) return true; sideChat(argument, content) }
        }
        return true
    }

    private fun act(title: Int, block: suspend () -> String?) = scope.launch { block()?.let { commands.show(ThreadAlert(UiText.of(title), UiText.Raw(it))) } }
    /** Set by the view model, which knows the last message. */
    var forkAll: () -> Unit = {}
    fun keepSession() = _state.update { it.copy(fresh = false) }

    private suspend fun startFresh() {
        _state.update { it.copy(fresh = false) }
        val a = api.post("/api/threads/$threadId/fresh-session").getOrNull()
        if (a?.ok != true) commands.show(ThreadAlert(UiText.of(R.string.fresh_session_failed), a?.body?.ifBlank { null }?.let { UiText.Raw(it) }))
    }

    private fun sideChat(question: String, content: DraftContent?) {
        val t = thread()
        val files = content?.files.orEmpty()
        val new = newSideChat(question, files, t.thread?.projectId.orEmpty(), threadId, t.thread?.providerInstanceId) ?: return
        content?.let(draft::clear)
        scope.launch {
            val id = "thr_${UUID.randomUUID().toString().take(8)}"
            val refusal = remote.dispatch("create_thread") {
                put("thread_id", id); put("project_id", new.projectId); put("title", new.title); put("provider_instance_id", new.provider ?: "claude-default"); put("model_id", t.thread?.modelId)
                // Never more access than the thread the question comes from.
                put("runtime_mode", t.runtimeMode); put("interaction_mode", "default"); put("use_worktree", false); put("base_branch", null as String?)
                put("parent_thread_id", threadId); put("link_origin", null as String?); put("is_side_chat", true)
            }
            if (refusal != null) { content?.let { draft.giveBack(it.text, it.files) }; notSent(refusal); return@launch }
            val sent = queue.send(turn(question, files, null).copy(threadId = id, model = t.thread?.modelId), null)
            if (sent.outcome == MessageSendOutcome.REFUSE) { content?.let { draft.giveBack(it.text, it.files) }; notSent(sent.result.failure) }
            commands.tell(ThreadEvent.OpenThread(id))
        }
    }

    fun openLimits() = scope.launch {
        val driver = catalog.choices.value.providers.firstOrNull { it.instanceId == thread().thread?.providerInstanceId }?.driverKind ?: thread().thread?.providerInstanceId?.substringBefore('-')
        val report = api.get("/api/usage/limits").getOrNull()?.takeIf { it.status == 200 }?.let { limitsReport(it.body, driver) }
        _state.update { it.copy(limits = report) }
        if (report == null) commands.show(ThreadAlert(UiText.of(R.string.limits_unavailable), UiText.of(R.string.limits_unavailable_detail)))
    }
    fun closeLimits() = _state.update { it.copy(limits = null) }

    private fun sendFeedback(reason: String) {
        val label = catalog.choices.value.providers.firstOrNull { it.instanceId == thread().thread?.providerInstanceId }
        val vendor = if (label?.driverKind == "codex") "OpenAI" else label?.label?.substringBefore(" (")?.ifBlank { null } ?: "the provider"
        val notice = FeedbackNotice(UUID.randomUUID().toString(), vendor)
        _state.update { it.copy(feedback = it.feedback + notice) }
        scope.launch {
            val a = api.post("/api/threads/$threadId/provider-feedback", buildJsonObject { put("reason", reason) }.toString()).getOrNull()
            val body = parseObject(a?.body)
            val id = body?.string("feedback_id")?.takeIf { a?.status == 200 }
            val done = if (id != null) notice.copy(sentId = id, vendor = body.string("vendor") ?: vendor)
            else notice.copy(failure = (body?.string("detail") ?: a?.body?.takeUnless { it.isBlank() || it.startsWith("{") })?.let { UiText.Raw(it) } ?: UiText.of(R.string.request_failed))
            _state.update { s -> s.copy(feedback = s.feedback.map { if (it.id == notice.id) done else it }) }
        }
    }
    fun dismissFeedback(id: String) = _state.update { s -> s.copy(feedback = s.feedback.filter { it.id != id }) }

    /** "Resume thread" of a queue that stopped. */
    fun resumeQueue() {
        if (_state.value.resuming) return
        _state.update { it.copy(resuming = true) }
        scope.launch {
            val a = api.post("/api/threads/$threadId/queue/resume").getOrNull()
            queueResumeFailure((a?.status ?: 0).toUShort(), a?.body.orEmpty())?.let { commands.show(ThreadAlert(UiText.of(R.string.queue_not_resumed), UiText.Raw(it))) }
            repo.call { refreshShell() }
            _state.update { it.copy(resuming = false) }
        }
    }
}
