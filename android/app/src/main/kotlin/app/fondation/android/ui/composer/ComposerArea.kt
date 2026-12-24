package app.fondation.android.ui.composer

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.objects
import app.fondation.android.data.parseObject
import app.fondation.android.data.rememberSetting
import app.fondation.android.data.string
import app.fondation.android.ui.attachments.ContextActions
import app.fondation.android.ui.attachments.ContextSheet
import app.fondation.android.ui.attachments.clipboardFiles
import app.fondation.android.ui.attachments.clipboardHasFile
import app.fondation.android.ui.attachments.rememberPickers
import app.fondation.android.ui.components.FondationSheet
import app.fondation.android.ui.components.FreshSessionBanner
import app.fondation.android.ui.components.SheetSize
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.ThreadSlot
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.ThreadScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.isRunWorking
import uniffi.fondation_client_core.promptSuggestion
import uniffi.fondation_client_core.extensionStatus
import uniffi.fondation_client_core.threadModelUnavailable

/** The message box beyond its text: menus, model, permissions, drafts (COMP). */
val ComposerArea = Area("composer") {
    threadSlot(ThreadSlot.AboveComposer, "composer-notices", order = 100) { Notices() }
    threadSlot(ThreadSlot.AboveComposer, "chatgpt-limit", order = 200) {
        val t = state.thread
        if (t?.runErrorCode == SHARING_LIMIT || t?.runErrorCode == SHARING_WORKSPACE_LIMIT) ChatGptLimitCard(t.runErrorCode == SHARING_WORKSPACE_LIMIT, t.limitResetAtMs)
    }
    threadSlot(ThreadSlot.AboveComposer, "extension-status", order = 610) { ExtensionStatusSlot() }
    threadSlot(ThreadSlot.AboveComposer, "model-unavailable", order = 1500) { ModelUnavailable() }
    threadSlot(ThreadSlot.TimelineEnd, "outbox", order = 100) {
        val waiting by graph.outbox.messages.collectAsStateWithLifecycle()
        val mine = waiting[threadId].orEmpty()
        LaunchedEffect(mine.size) { if (mine.isNotEmpty()) scrollToEnd() }
        OutboxBubbles(mine, { composer.retry(it) }, { composer.edit(it) }, { composer.discard(it) })
    }
    threadSlot(ThreadSlot.ComposerTop, "fresh-session", order = 50) {
        val composing by composer.state.collectAsStateWithLifecycle()
        if (composing.fresh) FreshSessionBanner({ composer.keepSession() })
    }

    screen<Route.ThreadSettings> { route -> ThreadSettings(route.threadId, graph, navigator) }
}

@Composable
private fun ThreadScope.Notices() {
    val composing by composer.state.collectAsStateWithLifecycle()
    val choices by composer.catalog.choices.collectAsStateWithLifecycle()
    // The panel speaks of the run that asked for it.
    LaunchedEffect(state.thread?.status, state.thread?.runId) { composer.closeLimits() }
    ComposerNotices(composing, choices, state.runtimeMode, ::setRuntimeMode, composer::dismissFeedback, composer::closeLimits)
}

@Composable
private fun ThreadScope.ExtensionStatusSlot() {
    val status by produceState<uniffi.fondation_client_core.ExtensionStatus?>(null, threadId, state.thread?.lastSeq) {
        val body = graph.daemon.get("/api/threads/$threadId/extension-statuses").getOrNull()?.takeIf { it.status == 200 }?.body ?: return@produceState
        value = extensionStatus(parseObject("""{"list":$body}""")?.objects("list").orEmpty().mapNotNull { it.string("text") })
    }
    status?.let { ExtensionPill(it) }
}

@Composable
private fun ThreadScope.ModelUnavailable() {
    val choices by composer.catalog.choices.collectAsStateWithLifecycle()
    val connection by graph.repository.connection.collectAsStateWithLifecycle()
    val t = state.thread ?: return
    if (connection != ConnectionState.ONLINE || !threadModelUnavailable(choices.providers, t.providerInstanceId, t.modelId)) return
    app.fondation.android.ui.components.CapsuleButton(
        stringResource(R.string.model_unavailable), { navigator.open(Route.ThreadSettings(threadId)) }, kind = app.fondation.android.ui.components.ButtonKind.Secondary, symbol = app.fondation.android.ui.symbols.Sym.Warning, size = 14, horizontal = 14, vertical = 8,
    )
}

/** The composer of the open thread. */
@Composable
fun ThreadScope.ThreadComposerBox(onStop: () -> Unit, focus: FocusRequester) {
    val context = LocalContext.current
    val draft = composer.draft
    val prefs = rememberSetting { modelPrefs() }
    val choices by composer.catalog.choices.collectAsStateWithLifecycle()
    val composing by composer.state.collectAsStateWithLifecycle()
    val picked by draft.picked.collectAsStateWithLifecycle()
    val text by draft.text.collectAsStateWithLifecycle()
    val files by draft.files.state.collectAsStateWithLifecycle()
    val contexts by draft.contexts.state.collectAsStateWithLifecycle()
    val feedState by feed.state.collectAsStateWithLifecycle()
    val connection by graph.repository.connection.collectAsStateWithLifecycle()
    val thread = state.thread
    val plan = remember(choices, prefs, picked, thread?.providerInstanceId, thread?.modelId) { composer.plan() }
    val working = isRunWorking(thread?.status.orEmpty()) || thread?.status == "awaiting_input"
    val empty = text.isBlank() && files.ready.isEmpty() && contexts.chips.isEmpty()
    // Text pasted as a file is part of the message: it does not leave without it.
    val pasting = files.files.any { it.phase is app.fondation.android.ui.attachments.FilePhase.Uploading && it.name.startsWith("pasted-text") }
    val facts = SendFacts(
        catalog.canOperate, working, !empty && !pasting, composing.sending, if (pasting) stringResource(R.string.attaching_pasted_text) else null, saving = false,
        resumes = !working && (thread?.queuedTurns ?: 0u) > 0u && empty && files.files.isEmpty(), resuming = composing.resuming, followUp = choices.followUp, simple = !prefs.advanced,
    )
    val compactable by produceState<Long?>(null, prefs.advanced, working, thread?.lastSeq, feedState.ready) { value = if (prefs.advanced && !working && feedState.ready) withContext(Dispatchers.Default) { composer.compactable() } else null }
    val suggestion by produceState<String?>(null, thread?.runId, working, connection) {
        value = if (working || connection != ConnectionState.ONLINE) null
        else graph.daemon.get("/api/threads/$threadId/prompt-suggestion").getOrNull()?.takeIf { it.status == 200 }?.let { promptSuggestion(it.body)?.text }?.ifBlank { null }
    }
    val intake = graph.drafts.intake
    val pickers = rememberPickers(draft.files, intake)
    val paste = { uris: List<android.net.Uri> -> draft.files.take(uris.count { context.contentResolver.getType(it)?.startsWith("image/") == true }) { intake.documents(uris) }; Unit }
    var opened by remember { mutableStateOf<ComposerContextReference?>(null) }
    val openModel = { navigator.open(Route.ThreadSettings(threadId)) }
    LaunchedEffect(draft) {
        draft.actions.collect {
            when (it) {
                ComposerAction.Send -> composer.send()
                ComposerAction.Model -> openModel()
                ComposerAction.Attach -> navigator.open(Route.AttachmentTray(threadId))
                ComposerAction.Camera -> pickers.camera()
                ComposerAction.Files -> pickers.files()
                ComposerAction.Paste -> paste(clipboardFiles(context))
                ComposerAction.Dictate -> runCatching { focus.requestFocus() }
            }
        }
    }
    val host = remember(composer, thread?.projectId, pickers) {
        ComposerHost(
            composer.catalog, graph.media, thread?.projectId, composer::send, onStop, composer::resumeQueue, onCommand = { composer.run(it, "") }, onModel = openModel, onOpenFile = { navigator.open(Route.AttachmentPreview(it.key)) },
            onOpenContext = { opened = it }, onInstructions = { actions.openFile(it) }, onContent = paste,
        )
    }
    val title = state.title.ifEmpty { stringResource(R.string.new_thread) }
    val areas = LocalAreas.current
    Column {
        ComposerBox(
            draft, host, facts, plan, prefs, choices,
            PlusActions(files.room, { clipboardHasFile(context) }, pickers.camera, pickers.photos, pickers.files, { paste(clipboardFiles(context)) }, { navigator.open(Route.SettingsPage("Connectors")) }, { draft.startSkill(); runCatching { focus.requestFocus() } }),
            PermissionChoice(state.runtimeMode, choices.ceiling, prefs.advanced, ::setRuntimeMode), compactable?.let { CompactionOffer(it, !composing.keepHistory, catalog.canOperate, composer::setCompacts) },
            placeholder = feedState.status?.placeholder ?: stringResource(R.string.reply_placeholder), label = stringResource(R.string.message_named, title), focus = focus, suggestion = suggestion,
            header = { areas.slot(ThreadSlot.ComposerTop).forEach { it.content(this@ThreadComposerBox) } }, trailing = { areas.slot(ThreadSlot.ComposerTrailing).forEach { it.content(this@ThreadComposerBox) } },
        )
        // Under the box, as wide as its text. The timeline does not show through it.
        if (!catalog.canOperate) Text(stringResource(R.string.cannot_control_task), Modifier.fillMaxWidth().background(Fondation.colors.screen).padding(start = 16.dp, end = 16.dp, bottom = 8.dp), Fondation.colors.muted, style = Type.dynamic(12))
    }
    opened?.let { ref ->
        FondationSheet({ opened = null }, size = SheetSize.Medium) {
            ContextSheet(ref, ContextActions(connection == ConnectionState.ONLINE, graph.media, { navigator.openThread(it) }, { actions.openFile(it) }, { draft.contexts.remove(ref.contextId) }, skillPath = { name -> catalog.skills.firstOrNull { it.name == name }?.path?.ifEmpty { null } })) { opened = null }
        }
    }
}

@Composable
private fun ThreadSettings(threadId: String?, graph: app.fondation.android.AppGraph, navigator: app.fondation.android.ui.shell.Navigator) {
    val settings = LocalSettings.current
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    val prefs = rememberSetting { modelPrefs() }
    val choices by graph.machineCatalog.choices.collectAsStateWithLifecycle()
    val shell by graph.repository.shell.collectAsStateWithLifecycle()
    // Without a thread: the new chat, in the project it is written for.
    val place by graph.newChat.state.collectAsStateWithLifecycle()
    val home = place.project?.id.takeIf { threadId == null }
    val draft = remember(threadId, home) { graph.drafts.of(DraftKey(threadId, home)) }
    val thread = shell?.activeThreads?.firstOrNull { it.id == threadId }
    val project = shell?.projects?.firstOrNull { it.id == (thread?.projectId ?: home) }
    val picked by draft.picked.collectAsStateWithLifecycle()
    val plan = remember(choices, prefs, thread, picked) { modelPlan(choices, prefs, thread, threadId, picked, project?.defaultProviderInstanceId) }
    LaunchedEffect(Unit) { if (choices.models.isEmpty()) graph.machineCatalog.load(); RecentModels(graph.daemon, settings).sync() }
    val mode by draft.mode.collectAsStateWithLifecycle()
    ModelSheetScreen(plan, choices, mode ?: thread?.runtimeMode ?: project?.defaultRuntimeMode?.ifBlank { null } ?: "auto", thread?.modelId ?: project?.defaultModelId, draft.text.collectAsStateWithLifecycle().value, { graph.machineCatalog.loadModels(refresh = true) }, onDone = { result ->
        result.model?.let { key ->
            if (key != plan.shown) { settings.set(ComposerKeys.MODEL, key); draft.picked.value = true }
            scope.launch { RecentModels(graph.daemon, settings).record(key) }
        }
        settings.set(ComposerKeys.EFFORT, result.effort)
        draft.mode.value = result.mode
        navigator.back()
    }, onClose = navigator::back)
}
