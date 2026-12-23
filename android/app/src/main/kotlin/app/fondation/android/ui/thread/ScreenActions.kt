package app.fondation.android.ui.thread

import android.content.Context
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.UriHandler
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.message.markdown.MessageHost
import app.fondation.android.ui.message.media.shareFiles
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.thread.feed.FeedState
import app.fondation.android.ui.thread.feed.ThreadCatalog
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.AssistantCitation
import uniffi.fondation_client_core.MarkdownLink
import uniffi.fondation_client_core.MarkdownLinkTarget
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineFailure
import uniffi.fondation_client_core.TimelineUserMessage
import uniffi.fondation_client_core.TimelineWork
import uniffi.fondation_client_core.isRequestLive

/**
 * What the rows ask of the thread on screen. Its values are derived: a row that reads [canAct] is
 * not drawn again when a word of the draft or of the streaming reply comes.
 */
@Stable
class ScreenActions(
    private val vm: ThreadViewModel, private val navigator: Navigator, private val graph: AppGraph, private val settings: SettingsStore, private val panel: WorkPanelState,
    private val tablet: Boolean,
) : TimelineActions {
    var state by mutableStateOf(ThreadState())
    var feed by mutableStateOf(FeedState())
    var catalog by mutableStateOf(ThreadCatalog())
    var online by mutableStateOf(false)
    override var reading by mutableStateOf<Reading?>(null)
    /** A quote of a message already sent, open to read. */
    var sentQuote by mutableStateOf<AssistantCitation?>(null)

    override val threadId = vm.threadId
    override val canAct by derivedStateOf { online && feed.ready && !feed.cached && catalog.canOperate }
    override val running by derivedStateOf { state.running }
    override val canOperate by derivedStateOf { catalog.canOperate }
    override val answering by derivedStateOf { state.answering }
    override val requests get() = vm.requests
    private val waiting by derivedStateOf { state.thread?.let { it.status to it.runId } }
    override fun isLive(runId: String) = isRequestLive(runId, waiting?.first, waiting?.second)
    override val skills by derivedStateOf { catalog.skills }

    override fun itemJson(itemId: String) = vm.feed.itemJson(itemId)
    override fun approve(requestId: String, approve: Boolean) = vm.approve(requestId, approve)
    override fun answer(requestId: String, text: String) = vm.answer(requestId, text)
    override suspend fun answerRequest(action: uniffi.fondation_client_core.RequestAction) = vm.answerRequest(action)

    override fun open(route: Route) = navigator.open(route)
    override fun openThread(threadId: String) = if (tablet) panel.read(threadId) else navigator.open(Route.Thread(threadId))
    override fun openFile(path: String) = panel.openFile(path)
    override fun openDiff(path: String) = panel.openFile(path, PanelSurface.Changes)
    override fun openAutomations() = navigator.open(Route.SettingsPage("Scheduled tasks"))

    override fun insert(text: String) = vm.insert(text)
    override fun useTemplate(prompt: String) { vm.useTemplate(prompt); vm.commands.tell(ThreadEvent.FocusComposer) }
    override fun send(text: String) { vm.sendText(text) }
    override fun fork(entry: TimelineEntry) { vm.commands.fork(entry.ordinal) }
    override fun quote(itemId: String, text: String) { vm.quote(itemId, text) }
    override fun openQuote(citation: AssistantCitation) { sentQuote = citation }
    override fun editFromHere(entry: TimelineEntry, message: TimelineUserMessage, revertFiles: Boolean) { vm.editFromHere(entry.ordinal, message, revertFiles) }
    override fun readAloud(itemId: String, text: String) {
        val now = graph.reader.state.value
        if (now?.text == text && now.paused) { graph.reader.resume(settings); return }
        if (!graph.reader.speak(text, itemId, settings)) vm.commands.show(ThreadAlert(UiText.of(R.string.read_aloud_failed), UiText.of(R.string.read_aloud_nothing)))
    }
    override fun formatLarge(itemId: String, text: String) = vm.feed.formatLarge(itemId, text)

    override fun steerRecord(text: String) = vm.followUps.steer(text)
    override fun alsoQueue(messageId: String) { vm.followUps.alsoQueue(messageId) }

    override fun setWorkOpen(work: TimelineWork, open: Boolean) = vm.feed.setWorkOpen(work.runId, work.firstItemId, work.running, open)
    override fun setPlanOpen(planId: String, open: Boolean) = vm.feed.setPlanOpen(planId, open)
    override fun setMessageOpen(itemId: String, open: Boolean) = vm.feed.setMessageOpen(itemId, open)

    override fun commandOutput(commandId: String) = vm.commands.output(commandId)
    override fun retry(failure: TimelineFailure) { vm.commands.retry(failure) { vm.sendText(it) } }
    override fun retrySetup() { vm.retryAfterSetup() }
    override fun rollback(checkpointId: String) { vm.commands.rollback(checkpointId) }
    override fun promoteSubagent(threadId: String) { vm.commands.promoteSubagent(threadId) }
}

/** What the content of the messages asks: its links, its files. */
class ThreadMessageHost(
    private val actions: ScreenActions, private val vm: ThreadViewModel, private val navigator: Navigator, private val graph: AppGraph, private val context: Context,
    private val scope: CoroutineScope, private val uri: UriHandler,
) : MessageHost {
    override val threadId = vm.threadId
    override val projectId get() = actions.state.thread?.projectId
    override val canReadFiles get() = actions.catalog.canReadFiles
    override val useTemplate = actions::useTemplate

    /** The folder the agent works in: a path under it is shown and opened relative to it. */
    private val roots: List<String>
        get() = listOfNotNull(actions.state.thread?.worktreePath, graph.repository.shell.value?.projects?.firstOrNull { it.id == projectId }?.rootPath).map { it.trimEnd('/') }.filter { it.isNotEmpty() }

    override fun openLink(link: MarkdownLink) {
        when (val target = link.target) {
            is MarkdownLinkTarget.Thread -> navigator.open(Route.Thread(target.threadId))
            is MarkdownLinkTarget.File -> openFile(target.path)
            is MarkdownLinkTarget.Web -> if (target.loopback) navigator.open(Route.LocalPreview(link.url)) else outside(link.url)
            MarkdownLinkTarget.Mail -> outside(link.url)
            // Their menu opens at the tap.
            is MarkdownLinkTarget.Skill, is MarkdownLinkTarget.Model, MarkdownLinkTarget.Refused -> Unit
        }
    }

    private fun outside(url: String) {
        if (runCatching { uri.openUri(url) }.isFailure) vm.commands.show(ThreadAlert(UiText.of(R.string.link_not_opened), UiText.Raw(url)))
    }

    override fun openFile(path: String) = actions.openFile(relativePath(path))
    override fun threadTitle(threadId: String) = graph.repository.shell.value?.activeThreads?.firstOrNull { it.id == threadId }?.title?.ifBlank { null }
    override fun relativePath(path: String) = roots.firstOrNull { path.startsWith("$it/") }?.let { path.removePrefix("$it/") } ?: path
    override fun fullPath(path: String) = if (path.startsWith("/")) path else roots.firstOrNull()?.let { "$it/$path" } ?: path

    override fun shareFile(path: String) {
        val project = projectId
        if (!actions.online) { failed(R.string.reconnect_and_try_again); return }
        if (project == null) { failed(R.string.file_not_loaded); return }
        scope.launch {
            runCatching { graph.media.projectFile(project, relativePath(path)) }
                .onSuccess { shareFiles(context, listOf(it)) }
                .onFailure { e -> if (e is kotlinx.coroutines.CancellationException) throw e; failed(R.string.file_not_loaded) }
        }
    }

    private fun failed(why: Int) = vm.commands.show(ThreadAlert(UiText.of(R.string.share_file_failed), UiText.of(why)))
}
