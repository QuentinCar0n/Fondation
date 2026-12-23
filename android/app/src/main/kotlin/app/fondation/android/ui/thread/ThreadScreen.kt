package app.fondation.android.ui.thread

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.UiError
import app.fondation.android.data.rememberSetting
import app.fondation.android.data.userText
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.FullScreenCover
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.registry.ThreadSlot
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.PaneDivider
import app.fondation.android.ui.shell.RenderGuard
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.shell.ThreadCommand
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.flow.filter
import uniffi.fondation_client_core.ConnectionState

/**
 * A thread: its header, the timeline drawn by the registered rows, the composer with its slots,
 * and the work panel. On a tablet the panel is a column at the right, on a phone it covers the
 * screen.
 */
@Composable
fun ThreadScreen(viewModel: ThreadViewModel, navigator: Navigator, graph: AppGraph, onBack: (() -> Unit)?, modifier: Modifier = Modifier) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val panel = rememberSaveable(saver = WorkPanelState.Saver) { WorkPanelState() }
    val tablet = LocalTablet.current
    val current by rememberUpdatedState(state)
    val scope = remember(viewModel, navigator, graph, panel, tablet) {
        object : ThreadScope {
            override val threadId = viewModel.threadId
            override val state get() = current
            override val navigator = navigator
            override val graph = graph
            override val panel = panel
            override val actions = object : TimelineActions {
                override val threadId = viewModel.threadId
                override val answering get() = current.answering
                override fun approve(requestId: String, approve: Boolean) = viewModel.approve(requestId, approve)
                override fun answer(requestId: String, text: String) = viewModel.answer(requestId, text)
                override fun open(route: Route) = navigator.open(route)
                override fun openThread(threadId: String) = if (tablet) panel.read(threadId) else navigator.openThread(threadId)
                override fun insert(text: String) = viewModel.insert(text)
            }
        }
    }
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

    if (tablet) {
        DockedPanel(scope, modifier) { ThreadColumn(viewModel, state, scope, onBack) }
    } else {
        ThreadColumn(viewModel, state, scope, onBack, modifier)
        if (panel.isOpen) FullScreenCover(panel::close) { WorkPanel(scope, docked = false) }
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

@Composable
private fun ThreadColumn(viewModel: ThreadViewModel, state: ThreadState, scope: ThreadScope, onBack: (() -> Unit)?, modifier: Modifier = Modifier) {
    val listState = rememberLazyListState()
    val connection by viewModel.connection.collectAsStateWithLifecycle()
    // Follow the end of the list until the user scrolls away from it. Decided when a scroll settles,
    // not when content grows (growth alone makes canScrollForward true).
    var following by remember { mutableStateOf(true) }
    LaunchedEffect(listState) {
        snapshotFlow { listState.isScrollInProgress }.filter { !it }.collect { following = !listState.canScrollForward }
    }
    val tail = state.items.lastOrNull()
    LaunchedEffect(state.items.size, tail?.text?.length) {
        if (following && state.items.isNotEmpty()) {
            // A huge offset is clamped: this lands on the very end of the last item, even a tall one.
            listState.scrollToItem(state.items.size - 1, scrollOffset = Int.MAX_VALUE)
        }
    }
    val direction = LocalLayoutDirection.current
    FondationPage(
        modifier,
        title = {
            ThreadTitle(
                state.title, project = state.project, machine = state.machine, working = state.running,
                connected = connection == ConnectionState.ONLINE, loading = state.titleLoading,
            )
        },
        onBack = onBack,
        actions = { scope.ThreadHeaderActions() },
        bottom = {
            Column(Modifier.fillMaxWidth().background(Fondation.colors.screen)) {
                Slot(scope, ThreadSlot.AboveComposer)
                state.error?.let {
                    Text(threadErrorText(it), Modifier.padding(horizontal = 16.dp, vertical = 4.dp), style = Type.scaled(13), color = Fondation.colors.danger)
                }
                Composer(
                    state.draft, state.sending, state.running, viewModel::onDraft, viewModel::send, viewModel::stop,
                    top = { Slot(scope, ThreadSlot.ComposerTop) },
                    leading = { SlotRow(scope, ThreadSlot.ComposerLeading) },
                    trailing = { SlotRow(scope, ThreadSlot.ComposerTrailing) },
                )
            }
        },
    ) { padding ->
        LazyColumn(
            Modifier.fillMaxSize(), listState,
            PaddingValues(
                start = 16.dp + padding.calculateStartPadding(direction), end = 16.dp + padding.calculateEndPadding(direction),
                top = padding.calculateTopPadding() + 12.dp, bottom = padding.calculateBottomPadding() + 12.dp,
            ),
            verticalArrangement = Arrangement.spacedBy(Dimens.timelineGap),
        ) {
            items(state.items, key = { it.id }) { item -> TimelineRow(item, scope.actions) }
            item(key = "slot:end") { Slot(scope, ThreadSlot.TimelineEnd) }
        }
        Column(Modifier.fillMaxWidth().padding(top = padding.calculateTopPadding()), horizontalAlignment = Alignment.CenterHorizontally) {
            Slot(scope, ThreadSlot.UnderHeader)
        }
    }
}

@Composable
private fun Slot(scope: ThreadScope, slot: ThreadSlot) = LocalAreas.current.slot(slot).forEach { it.content(scope) }

@Composable
private fun SlotRow(scope: ThreadScope, slot: ThreadSlot) {
    val specs = LocalAreas.current.slot(slot)
    if (specs.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) { specs.forEach { it.content(scope) } }
}

private fun threadErrorText(e: UiError): String = when (e) {
    UiError.Busy -> BUSY_MESSAGE
    UiError.Network -> "Could not reach your computer. Try again."
    UiError.Unauthorized, UiError.Revoked -> "This device is no longer allowed. Pair it again."
    UiError.ThreadClosed -> "This thread is closed."
    is UiError.Server -> "The server answered an error (${e.code}). ${e.detail}"
    is UiError.Other -> e.userText()
    else -> "Something went wrong. Try again."
}
