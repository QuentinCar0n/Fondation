package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.FullScreenCover
import app.fondation.android.ui.components.LocalToasts
import app.fondation.android.ui.message.markdown.LocalMarkdownOptions
import app.fondation.android.ui.message.markdown.LocalMessageHost
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.PaneDivider
import app.fondation.android.ui.shell.RenderGuard
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.shell.ThreadCommand
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.feed.feedSettings
import app.fondation.android.ui.thread.list.rememberFeedScroll
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState

/**
 * A thread: its header, the timeline drawn by the registered rows, the composer with its slots,
 * and the work panel. On a tablet the panel is a column at the right, on a phone it covers the
 * screen.
 */
@Composable
fun ThreadScreen(viewModel: ThreadViewModel, navigator: Navigator, graph: AppGraph, onBack: (() -> Unit)?, modifier: Modifier = Modifier) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val feeds = viewModel.feed.state.collectAsStateWithLifecycle(context = Dispatchers.Main.immediate)
    val catalog by viewModel.catalog.collectAsStateWithLifecycle()
    val connection by viewModel.connection.collectAsStateWithLifecycle()
    val reading by graph.reader.state.collectAsStateWithLifecycle()
    val panel = rememberSaveable(saver = WorkPanelState.Saver) { WorkPanelState() }
    val tablet = LocalTablet.current
    val settings = LocalSettings.current
    val motion = LocalMotion.current
    val context = LocalContext.current
    val uri = LocalUriHandler.current
    val coroutines = rememberCoroutineScope()
    val scroll = rememberFeedScroll()
    val focus = remember { FocusRequester() }
    var quoteOpen by rememberSaveable { mutableStateOf(false) }

    val actions = remember(viewModel, navigator, graph, settings, panel, tablet) { ScreenActions(viewModel, navigator, graph, settings, panel, tablet) }
    // Before the first row is drawn too.
    remember(actions) { androidx.compose.runtime.snapshots.Snapshot.withoutReadObservation { actions.state = state; actions.feed = feeds.value; actions.catalog = catalog; actions.online = connection == ConnectionState.ONLINE; actions.reading = reading } }
    LaunchedEffect(actions, feeds) { snapshotFlow { feeds.value }.collect { actions.feed = it } }
    SideEffect { actions.state = state; actions.catalog = catalog; actions.online = connection == ConnectionState.ONLINE; actions.reading = reading }
    val host = remember(actions, context, uri) { ThreadMessageHost(actions, viewModel, navigator, graph, context, coroutines, uri) }

    val scope = remember(actions, scroll, motion) {
        object : ThreadScope {
            override val threadId = viewModel.threadId
            override val state get() = actions.state
            override val navigator = navigator
            override val graph = graph
            override val actions = actions
            override val panel = panel
            override val feed = viewModel.feed
            override val commands = viewModel.commands
            override val catalog get() = actions.catalog
            override val stopWatch = viewModel.stopWatch
            override val dialogs = MenuDialogs()
            override val awayFromEnd get() = scroll.far
            override fun scrollToEnd() { coroutines.launch { scroll.scrollToEnd(animated = !motion.reduced) } }
            override fun jumpTo(itemId: String) {
                coroutines.launch { if (!jump(viewModel, scroll, itemId, animated = !motion.reduced)) commands.show(ThreadAlert(UiText.of(R.string.quote_not_located), UiText.of(R.string.message_not_in_thread))) }
            }
            override fun setRuntimeMode(mode: String) = viewModel.setRuntimeMode(mode)
            override fun setQuote(quote: QuoteDraft?) = viewModel.setQuote(quote)
            override val composer = viewModel.composer
            override fun openQuoteSheet() { quoteOpen = true }
            override fun reload() = viewModel.retryLoad()
            override fun dismissError() = viewModel.dismissError()
        }
    }

    ThreadEvents(viewModel, scope, navigator, onBack, focus)
    TurnEndHaptics(state.thread?.status, state.thread?.runId)
    LaunchedEffect(navigator.shell, scope) {
        navigator.shell.threadCommands.collect {
            when (it) {
                ThreadCommand.Files -> panel.open(PanelSurface.Files)
                ThreadCommand.Terminal -> panel.open(PanelSurface.Terminal)
                ThreadCommand.Review -> navigator.open(Route.Review(viewModel.threadId))
            }
        }
    }
    val shellState by navigator.shell.state.collectAsStateWithLifecycle()
    LaunchedEffect(shellState.insert) { navigator.shell.takeInsert(viewModel.threadId, null)?.let { viewModel.insert(it.text) } }

    val options = remember(catalog) { settings.feedSettings(catalog).markdown }
    CompositionLocalProvider(LocalMessageHost provides host, LocalMarkdownOptions provides options) {
        val column: @Composable (Modifier) -> Unit = { ThreadColumn(viewModel, state, feeds, scope, actions, scroll, focus, onBack, it) }
        if (tablet) {
            DockedPanel(scope, modifier) { column(Modifier) }
        } else {
            column(modifier)
            if (panel.isOpen) FullScreenCover(panel::close) { WorkPanel(scope, docked = false) }
        }
        ThreadDialogs(scope, actions, quoteOpen) { quoteOpen = false }
    }
}

/** What the view model asks of the screen, once: toasts, haptics, moves. */
@Composable
private fun ThreadEvents(vm: ThreadViewModel, scope: ThreadScope, navigator: Navigator, onBack: (() -> Unit)?, focus: FocusRequester) {
    val toasts = LocalToasts.current
    val haptics = rememberHaptics()
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(vm, scope) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            vm.commands.events.collect { e ->
                when (e) {
                    is ThreadEvent.Done -> toasts.success(e.text.text(context))
                    is ThreadEvent.Replace -> navigator.replace(Route.Thread(e.threadId))
                    is ThreadEvent.OpenThread -> scope.actions.openThread(e.threadId)
                    is ThreadEvent.Feel -> haptics.play(e.moment)
                    ThreadEvent.ScrollToEnd -> scope.scrollToEnd()
                    is ThreadEvent.JumpTo -> scope.jumpTo(e.itemId)
                    // The sheet follows the state.
                    ThreadEvent.ChooseQuote -> Unit
                    ThreadEvent.FocusComposer -> runCatching { focus.requestFocus() }
                    ThreadEvent.Close -> onBack?.invoke() ?: navigator.back()
                    ThreadEvent.NotFound -> navigator.shell.threadNotFound(vm.threadId)
                }
            }
        }
    }
}

/** The thread and, at its right, the panel with a divider to size it. */
@Composable
private fun DockedPanel(scope: ThreadScope, modifier: Modifier, content: @Composable () -> Unit) {
    val panel = scope.panel
    val settings = LocalSettings.current
    val saved = rememberSetting { int(SettingKeys.INSPECTOR_WIDTH) }
    var width by remember(saved) { mutableStateOf(saved.dp) }
    var readerCover by remember { mutableStateOf(false) }
    BoxWithConstraints(modifier.fillMaxSize()) {
        val total = maxWidth
        // The thread keeps a readable column, whatever width was chosen on a larger window.
        val shown = minOf(width, (total - 320.dp).coerceAtLeast(Dimens.inspectorMin))
        Row(Modifier.fillMaxSize()) {
            if (!(panel.isOpen && panel.maximized)) {
                Column(Modifier.weight(1f).fillMaxHeight()) {
                    Box(Modifier.weight(1f)) { content() }
                    if (panel.terminalDrawer) Box(Modifier.fillMaxWidth().height(280.dp)) { TerminalDrawer(scope) }
                }
            }
            if (panel.isOpen) {
                if (!panel.maximized) PaneDivider(
                    stringResource(if (panel.surface == PanelSurface.Files) R.string.resize_detail_pane else R.string.resize_inspector),
                    shown, Dimens.inspectorMin..Dimens.inspectorMax, onWidth = { width = it },
                    onDone = { settings.set(SettingKeys.INSPECTOR_WIDTH, width.value.toInt()) },
                )
                Box(if (panel.maximized) Modifier.weight(1f) else Modifier.width(shown)) {
                    RenderGuard("inspector", stringResource(R.string.inspector_failed), stringResource(R.string.close_inspector), panel::close) {
                        val reader = panel.readerThread
                        if (reader != null) ThreadReader(scope.graph.repository, reader, onBack = panel::close) { readerCover = true }
                        else WorkPanel(scope, docked = true)
                    }
                }
            }
        }
    }
    panel.readerThread?.takeIf { readerCover }?.let { id ->
        FullScreenCover({ readerCover = false }) { ThreadReader(scope.graph.repository, id, fullScreen = true) { readerCover = false } }
    }
}

@Composable
private fun TerminalDrawer(scope: ThreadScope) {
    val drawer = remember(scope) {
        object : app.fondation.android.ui.registry.PanelScope {
            override val thread = scope
            @Composable override fun Header(actions: List<app.fondation.android.ui.registry.PanelAction>, subtitle: String?) {}
            override fun close() = scope.panel.toggleTerminalDrawer()
        }
    }
    LocalAreas.current.panel(PanelSurface.Terminal)?.invoke(drawer)
}
