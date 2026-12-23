package app.fondation.android.ui.thread

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.CoreDaemonApi
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.SettingsStore
import app.fondation.android.data.ThreadRemote
import app.fondation.android.data.UiError
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.data.uiError
import app.fondation.android.ui.approvals.ThreadRequests
import app.fondation.android.data.userText
import app.fondation.android.ui.thread.feed.CatalogLoader
import app.fondation.android.ui.thread.feed.ThreadCatalog
import app.fondation.android.ui.thread.feed.ThreadFeed
import app.fondation.android.ui.thread.feed.feedSettings
import app.fondation.android.ui.thread.status.StopWatch
import java.util.UUID
import kotlin.random.Random
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.RequestAction
import uniffi.fondation_client_core.SendOptions
import uniffi.fondation_client_core.ThreadLoadRetry
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.TimelineAsset
import uniffi.fondation_client_core.TimelineUserMessage
import uniffi.fondation_client_core.markdownTemplateAppend
import uniffi.fondation_client_core.requestCall
import uniffi.fondation_client_core.requestFailure
import uniffi.fondation_client_core.validatedRuntimeMode

const val THREAD_ID_KEY = "threadId"
const val BUSY_MESSAGE = "This thread is busy. Try again when the turn ends."

private val RUNNING_STATUSES = setOf("starting", "running", "awaiting_input", "compacting", "awaiting_checkpoint")

/** True while the daemon is working on the thread (a turn can be interrupted). */
fun isRunningStatus(status: String?): Boolean = status in RUNNING_STATUSES

/** What the header, the composer and the slots of a thread show. The rows are in [ThreadFeed.state]. */
data class ThreadState(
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
    /** The thread as the machine knows it, null until its page or the list has it. */
    val thread: ThreadView? = null,
    /** The passage the next message answers. */
    val quote: QuoteDraft? = null,
    /** The places to choose from, while the sheet asks. */
    val quoteChoices: QuoteChoices? = null,
    /** Files that came back with "Edit from here": they go with the next message. */
    val attachments: List<TimelineAsset> = emptyList(),
    /** The first page keeps failing: what the machine said. */
    val loadFailure: String? = null,
    val pickedMode: String? = null,
) {
    val archived: Boolean get() = thread?.archivedAtMs != null
    /** The mode the next message runs with: the one chosen here, else that of the thread. */
    val runtimeMode: String get() = validatedRuntimeMode(pickedMode ?: thread?.runtimeMode.orEmpty())
}

class ThreadViewModel(
    private val repo: FondationRepository, savedState: SavedStateHandle, private val settings: SettingsStore, private val api: DaemonApi = CoreDaemonApi(repo),
) : ViewModel() {
    private data class Local(
        val draft: String = "",
        val sending: Boolean = false,
        val error: UiError? = null,
        val answering: Set<String> = emptySet(),
        val quote: QuoteDraft? = null,
        val quoteChoices: QuoteChoices? = null,
        val attachments: List<TimelineAsset> = emptyList(),
        val loadFailure: String? = null,
        val pickedMode: String? = null,
    )

    val connection: StateFlow<ConnectionState> = repo.connection
    val threadId: String = requireNotNull(savedState.get<String>(THREAD_ID_KEY)) { "missing threadId" }

    private val local = MutableStateFlow(Local())
    private val catalogLoader = CatalogLoader(api)
    private val _catalog = MutableStateFlow(ThreadCatalog())
    val catalog: StateFlow<ThreadCatalog> = _catalog.asStateFlow()

    val feed = ThreadFeed(repo, threadId, combine(settings.revision, _catalog) { _, c -> settings.feedSettings(c) }.distinctUntilChanged(), viewModelScope)
    val remote = ThreadRemote(api, repo)
    val commands = ThreadCommands(threadId, remote, viewModelScope) { state.value.title.ifEmpty { "Thread" } }
    val stopWatch = StopWatch(threadId, remote, viewModelScope, commands::show)

    val followUps = FollowUps(threadId, api, viewModelScope, commands::show)
    val requests = ThreadRequests(threadId, api, repo, viewModelScope, project = { state.value.thread?.projectId }) { repo.call { refreshShell() } }
    private var setup: Job? = null

    // Kept while the draft is unchanged, so a retry or a double tap is one message on the daemon.
    private var idempotencyKey: String? = null
    private val loads = ThreadLoadRetry()
    private var reload: Job? = null

    val state: StateFlow<ThreadState> = combine(feed.state.map { it.page?.thread }.distinctUntilChanged(), repo.shell, local) { page, shell, l ->
        val listed = shell?.activeThreads?.firstOrNull { it.id == threadId }
        val thread = page ?: listed
        ThreadState(
            running = isRunningStatus((listed ?: thread)?.status), draft = l.draft, sending = l.sending, error = l.error,
            title = thread?.title.orEmpty(), answering = l.answering,
            project = shell?.projects?.firstOrNull { it.id == thread?.projectId && !it.isNoProject }?.name,
            machine = shell?.environmentName?.ifBlank { null },
            titleLoading = thread == null, thread = thread, quote = l.quote, quoteChoices = l.quoteChoices, attachments = l.attachments,
            loadFailure = l.loadFailure, pickedMode = l.pickedMode,
        )
    }.stateIn(viewModelScope, SharingStarted.Eagerly, ThreadState())

    init {
        // Opened now, and again each time the connection comes back online: a cold start from a
        // notification opens the screen before the attach ends, and a reconnect may need it too.
        viewModelScope.launch {
            var first = true
            repo.connection.collect { c ->
                if (first || c == ConnectionState.ONLINE) { reload?.cancel(); loads.reset(threadId); open(reportFailure = c == ConnectionState.ONLINE) }
                if (c == ConnectionState.ONLINE) { followSetup(); followUps.load(); readCatalog() }
                first = false
            }
        }
        viewModelScope.launch {
            state.map { it.thread?.projectId }.filterNotNull().distinctUntilChanged().collect { if (repo.connection.value == ConnectionState.ONLINE) readCatalog() }
        }
    }

    /** The folder of the thread, read while the machine prepares it. */
    private fun followSetup() {
        setup?.cancel()
        setup = viewModelScope.launch {
            val script = { repo.shell.value?.projects?.firstOrNull { it.id == state.value.thread?.projectId }?.setupScript }
            commands.followWorktree(waiting = { state.value.thread?.worktreePath == null && feed.state.value.page.let { it == null || it.totalItems <= 3uL } }) { feed.setWorktreeSetup(it, script()) }
        }
    }

    fun setRuntimeMode(mode: String) = local.update { it.copy(pickedMode = validatedRuntimeMode(mode)) }

    private suspend fun readCatalog() { _catalog.value = catalogLoader.load(_catalog.value, state.value.thread?.projectId) }

    private var openError: UiError? = null

    /** A failure is shown only when online: offline, the connection label already says why. */
    private suspend fun open(reportFailure: Boolean) {
        val e = repo.openThread(threadId).exceptionOrNull()
        if (e == null) {
            loads.loaded(threadId)
            // Clears only the error this call set, not a send or answer failure shown since.
            local.update { it.copy(error = if (openError != null && it.error == openError) null else it.error, loadFailure = null) }
            openError = null
            return
        }
        val error = e.uiError
        if (error is UiError.Server && error.code == 404) { commands.tell(ThreadEvent.NotFound); return }
        val wait = loads.failed(threadId, threadErrorText(error), !reportFailure, Random.nextDouble())
        val page = feed.state.value.ready
        local.update { it.copy(loadFailure = loads.failure(threadId, page)?.message) }
        if (reportFailure && (page || wait == null)) {
            openError = error
            local.update { it.copy(error = error) }
        }
        if (reportFailure && wait != null) reload = viewModelScope.launch { delay(wait.toLong()); open(true) }
    }

    /** "Retry" of a thread that does not load. */
    fun retryLoad() {
        reload?.cancel()
        loads.reset(threadId)
        local.update { it.copy(loadFailure = null, error = null) }
        viewModelScope.launch { open(reportFailure = repo.connection.value == ConnectionState.ONLINE) }
    }

    fun dismissError() = local.update { it.copy(error = null) }

    fun loadEarlier(onDone: () -> Unit = {}) = window(onDone) { loadEarlier(threadId) }
    fun loadGap(itemId: String, onDone: () -> Unit) = window(onDone) { loadGap(threadId, itemId) }
    fun loadAround(ordinal: ULong, onDone: () -> Unit) = window(onDone) { loadAround(threadId, ordinal) }

    private fun window(onDone: () -> Unit, load: suspend app.fondation.android.data.CoreClient.() -> Unit) = viewModelScope.launch {
        report(repo.call(load).exceptionOrNull())
        onDone()
    }

    // The composer.

    fun onDraft(text: String) {
        if (text != local.value.draft) idempotencyKey = null
        local.update { it.copy(draft = text, error = null) }
    }

    /** Adds a text that comes from elsewhere (a link, a quote) after the draft. Nothing is sent. */
    fun insert(text: String) {
        val draft = local.value.draft
        onDraft(if (draft.isBlank()) text else draft.trimEnd() + "\n\n" + text)
    }

    /** "Use template": its prompt joins the draft, once. */
    fun useTemplate(prompt: String) = onDraft(markdownTemplateAppend(prompt, local.value.draft))

    fun removeAttachment(asset: TimelineAsset) = local.update { it.copy(attachments = it.attachments - asset) }

    fun send() {
        val l = local.value
        val typed = l.draft.trim()
        if ((typed.isEmpty() && l.attachments.isEmpty()) || l.sending) return
        val text = l.quote?.takeIf { typed.isNotEmpty() }?.let { it.link(environmentId(), threadId) + "\n\n" + typed } ?: typed
        val key = idempotencyKey ?: UUID.randomUUID().toString().also { idempotencyKey = it }
        local.value = l.copy(sending = true, error = null)
        viewModelScope.launch {
            val failure = deliver(text, l.attachments, key)
            if (failure == null) {
                idempotencyKey = null
                commands.tell(ThreadEvent.ScrollToEnd)
                // Keep what was typed or picked while the request was in flight.
                local.update { now ->
                    now.copy(
                        draft = now.draft.takeIf { it != l.draft }.orEmpty(), sending = false, error = null,
                        quote = now.quote.takeIf { it != l.quote }, attachments = now.attachments - l.attachments.toSet(),
                    )
                }
            } else {
                local.update { it.copy(sending = false, error = failure) }
            }
        }
    }

    private suspend fun deliver(text: String, files: List<TimelineAsset>, key: String): UiError? {
        if (files.isEmpty()) return repo.call { sendMessage(threadId, text, SendOptions(idempotencyKey = key, runtimeMode = local.value.pickedMode)) }.exceptionOrNull()?.uiError
        val refusal = remote.dispatch("send_turn") {
            put("thread_id", threadId)
            put("run_id", "run_$key")
            put("text", text)
            local.value.pickedMode?.let { put("runtime_mode", it) }
            put("attachments", JsonArray(files.map { f -> buildJsonObject { put("hash_blake3", f.hashBlake3); put("filename", f.filename); put("mime", f.mime); put("size_bytes", f.sizeBytes.toLong()) } }))
        }
        return refusal?.let { UiError.Other(it) }
    }

    /** The other requests of an agent. Null once the machine took the answer. */
    suspend fun answerRequest(action: RequestAction): String? {
        val call = requestCall(threadId, action, "")
        val answer = api.post(call.path, call.body).getOrNull()
        return requestFailure((answer?.status ?: 0).toUShort(), answer?.body.orEmpty())
    }

    private fun environmentId() = repo.shell.value?.environment?.environmentId ?: "local"

    /** Sends a text as it is: the page of a tool asked for it, or an older machine cannot retry a turn. */
    fun sendText(text: String) = viewModelScope.launch {
        report(repo.call { sendMessage(threadId, text, SendOptions(idempotencyKey = UUID.randomUUID().toString())) }.exceptionOrNull())
    }

    /** "Retry" of a run that its worktree stopped: the last message goes again, once the folder is there. */
    fun retryAfterSetup() = viewModelScope.launch(kotlinx.coroutines.Dispatchers.Default) { 
        feed.retryAfterSetup()?.let { r -> deliver(r.text, r.attachments, UUID.randomUUID().toString())?.let { e -> local.update { it.copy(error = e) } } }
    }

    fun stop() {
        stopWatch.asked()
        viewModelScope.launch { report(repo.call { interrupt(threadId) }.exceptionOrNull()) }
    }

    // Quotes. The rules of the places are in the core.

    /** "Reply to this response" quotes the whole reply; "Cite" a passage of it. */
    fun quote(itemId: String, text: String) = viewModelScope.launch {
        val probe = QuoteDraft(itemId, text)
        if (probe.link(environmentId(), threadId).length + 2 + local.value.draft.length > QuoteDraft.MAX_INPUT) {
            commands.show(ThreadAlert(UiText.of(app.fondation.android.R.string.quote_too_long_to_send), UiText.of(app.fondation.android.R.string.quote_too_long_to_send_detail)))
            return@launch
        }
        val source = feed.quoteSource(text, itemId)
        when {
            source == null -> commands.show(ThreadAlert(UiText.of(app.fondation.android.R.string.quote_not_located), UiText.of(app.fondation.android.R.string.quote_not_located_detail)))
            source.places.size > 1 -> { local.update { it.copy(quoteChoices = QuoteChoices(source.itemId, text, source.places)) }; commands.tell(ThreadEvent.ChooseQuote) }
            else -> setQuote(QuoteDraft(source.itemId, text, source.places.firstOrNull()))
        }
    }

    fun setQuote(quote: QuoteDraft?) {
        idempotencyKey = null
        local.update { it.copy(quote = quote, quoteChoices = null) }
        if (quote != null) commands.tell(ThreadEvent.FocusComposer)
    }

    fun commentQuote(comment: String) = local.update { it.copy(quote = it.quote?.copy(comment = comment)) }

    fun editFromHere(ordinal: ULong, message: TimelineUserMessage, revertFiles: Boolean) = commands.editFromHere(ordinal, message, revertFiles) { m ->
        // What the user was writing is not lost: the message comes before it.
        val draft = local.value.draft
        onDraft(if (draft.isBlank()) m.fullText else m.fullText + "\n\n" + draft)
        local.update { it.copy(attachments = (m.attachments.map { a -> a.asset } + it.attachments).distinct()) }
        commands.tell(ThreadEvent.FocusComposer)
    }

    // Answers.

    fun approve(requestId: String, approve: Boolean) = answerOnce(requestId) { answerApproval(threadId, requestId, approve) }

    fun answer(requestId: String, text: String) {
        if (text.isBlank()) return
        answerOnce(requestId) { answerQuestion(threadId, requestId, text) }
    }

    /** A request is answered once, and only when the machine confirmed what is on screen. */
    private fun answerOnce(requestId: String, block: suspend app.fondation.android.data.CoreClient.() -> Unit) {
        if (feed.state.value.cached || requestId in local.value.answering) return
        local.update { it.copy(answering = it.answering + requestId, error = null) }
        viewModelScope.launch {
            val failure = repo.call(block).exceptionOrNull()
            // Released when the call returns: a failure, or a card that stays pending, can be answered again.
            local.update { it.copy(answering = it.answering - requestId) }
            report(failure)
        }
    }

    private fun report(e: Throwable?) {
        if (e != null) local.update { it.copy(error = e.uiError) }
    }
}

/** The raw `kind` of an item, for the functions of the core that read one. */
fun kindJson(itemJson: String?): String? = parseObject(itemJson)?.get("kind")?.toString()

internal fun requestIdOf(itemJson: String?): String? = parseObject(kindJson(itemJson))?.string("request_id")

fun threadErrorText(e: UiError): String = when (e) {
    UiError.Busy -> BUSY_MESSAGE
    UiError.Network -> "Could not reach your computer. Try again."
    UiError.Unauthorized, UiError.Revoked -> "This device is no longer allowed. Pair it again."
    UiError.ThreadClosed -> "This thread is closed."
    is UiError.Server -> e.detail.ifBlank { "The server answered an error (${e.code})." }
    is UiError.Other -> e.userText()
    else -> "Something went wrong. Try again."
}
