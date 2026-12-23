package app.fondation.android.ui.thread

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.interaction.DragInteraction
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.ThreadSlot
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.thread.feed.DayItem
import app.fondation.android.ui.thread.feed.FeedItem
import app.fondation.android.ui.thread.feed.FeedState
import app.fondation.android.ui.thread.feed.FixedItem
import app.fondation.android.ui.thread.feed.FixedRow
import app.fondation.android.ui.thread.feed.GapItem
import app.fondation.android.ui.thread.feed.MarkItem
import app.fondation.android.ui.thread.feed.ReplyItem
import app.fondation.android.ui.thread.feed.RowItem
import app.fondation.android.ui.thread.list.FeedColumn
import app.fondation.android.ui.thread.list.FeedScroll
import app.fondation.android.ui.thread.list.Timeline
import app.fondation.android.ui.thread.rows.LifecycleLine
import app.fondation.android.ui.thread.rows.ReplyRow
import app.fondation.android.ui.thread.status.CompactingFooter
import app.fondation.android.ui.thread.status.DayDivider
import app.fondation.android.ui.thread.status.EmptyThread
import app.fondation.android.ui.thread.status.EndControl
import app.fondation.android.ui.thread.status.HistoryButton
import app.fondation.android.ui.thread.status.LoadFailed
import app.fondation.android.ui.thread.status.SettledLine
import app.fondation.android.ui.thread.status.SnoozedLine
import app.fondation.android.ui.thread.status.ThreadSkeleton
import app.fondation.android.ui.thread.status.WorkingRow
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.ProviderInstanceName
import uniffi.fondation_client_core.threadAccount

/** The page: the timeline from edge to edge, under the header and under what floats over its end. */
@Composable
internal fun ThreadColumn(
    vm: ThreadViewModel, state: ThreadState, feed: FeedState, scope: ThreadScope, actions: ScreenActions, scroll: FeedScroll, focus: FocusRequester, onBack: (() -> Unit)?, modifier: Modifier,
) {
    val connection by vm.connection.collectAsStateWithLifecycle()
    ThreadPosition(vm, scroll, scope.graph)
    val keyboard = LocalSoftwareKeyboardController.current
    LaunchedEffect(scroll, keyboard) { scroll.list.interactionSource.interactions.collect { if (it is DragInteraction.Start) keyboard?.hide() } }
    FondationPage(
        modifier,
        title = {
            ThreadTitle(
                state.title, project = state.project, machine = state.machine, account = accountLabel(scope), working = state.running,
                connected = connection == ConnectionState.ONLINE, loading = state.titleLoading,
            )
        },
        onBack = onBack,
        actions = { scope.ThreadHeaderActions() },
        bottom = { BottomStack(vm, state, scope, focus) },
    ) { padding ->
        // The row is the same function as long as the thread is on screen: only a row whose item changed is drawn again.
        val row: @Composable (FeedItem) -> Unit = remember(vm, scope, actions) { { item -> FeedRow(item, vm, scope, actions) } }
        if (feed.ready) Timeline(feed.items, scroll, padding, row = row)
        Opening(!feed.ready, state.loadFailure, Modifier.padding(padding), scope::reload)
        Column(Modifier.fillMaxWidth().padding(top = padding.calculateTopPadding()), horizontalAlignment = Alignment.CenterHorizontally) { Slot(scope, ThreadSlot.UnderHeader) }
        val end = padding.calculateEndPadding(LocalLayoutDirection.current)
        EndControl(scroll.far && feed.ready, vm.feed, feed, Modifier.align(Alignment.BottomEnd).padding(end = end + 12.dp, bottom = padding.calculateBottomPadding() + 8.dp), scope::scrollToEnd)
    }
}

/** The skeleton, or why the first page does not come. It fades over the timeline once it is there. */
@Composable
private fun Opening(opening: Boolean, failure: String?, modifier: Modifier, onRetry: () -> Unit) {
    AnimatedVisibility(opening, enter = fadeIn(tween(0)), exit = fadeOut(tween(220))) {
        if (failure != null) LoadFailed(failure, modifier, onRetry) else ThreadSkeleton(modifier.padding(top = 4.dp, bottom = 16.dp))
    }
}

/** One item of the list. */
@Composable
private fun FeedRow(item: FeedItem, vm: ThreadViewModel, scope: ThreadScope, actions: ScreenActions) {
    when (item) {
        is ReplyItem -> ReplyRow(item, actions)
        is RowItem -> TimelineRowView(item.row, actions.state.thread?.runStartedAtMs, actions)
        is DayItem -> DayDivider(item.day)
        is GapItem -> {
            var loading by remember(item) { mutableStateOf(false) }
            HistoryButton(stringResource(R.string.load_skipped), stringResource(R.string.loading_skipped), Sym.More, loading) { loading = true; vm.loadGap(item.firstItemId) { loading = false } }
        }
        is MarkItem -> LocalAreas.current.mark(item.id)?.invoke(scope)
        is FixedItem -> FixedRowView(item.row, vm, scope, actions)
    }
}

@Composable
private fun FixedRowView(row: FixedRow, vm: ThreadViewModel, scope: ThreadScope, actions: ScreenActions) {
    when (row) {
        FixedRow.Header -> Column(verticalArrangement = Arrangement.spacedBy(6.dp)) { Slot(scope, ThreadSlot.TimelineTop) }
        FixedRow.LoadEarlier -> {
            var loading by remember { mutableStateOf(false) }
            HistoryButton(stringResource(R.string.load_earlier), stringResource(R.string.loading_earlier), Sym.ExpandUp, loading) { loading = true; vm.loadEarlier { loading = false } }
        }
        FixedRow.Empty -> EmptyThread(actions.running)
        FixedRow.Working -> {
            val feed = actions.feed
            feed.working?.let { WorkingRow(it, actions.state.thread?.providerInstanceId.orEmpty(), scope.threadId) }
        }
        FixedRow.Compacting -> CompactingFooter()
        FixedRow.GuestShare -> Slot(scope, ThreadSlot.TimelineGuest)
        FixedRow.Settled -> actions.state.thread?.settledAtMs?.let { SettledLine(it, scope.commands::unsettle) }
        FixedRow.Background -> Slot(scope, ThreadSlot.TimelineBackground)
        // The composer area, which knows the account chosen, draws both ends of the handoff.
        FixedRow.HandoffPending -> LocalAreas.current.mark("handoff-pending")?.invoke(scope) ?: LifecycleLine(Sym.Handoff, stringResource(R.string.handoff_pending))
        FixedRow.Lifecycle -> actions.state.thread?.snoozedUntilMs?.let { SnoozedLine(it, scope.commands::wake) }
        FixedRow.End -> Slot(scope, ThreadSlot.TimelineEnd)
    }
}

/** What floats over the end of the timeline: the lines of the areas, then the composer or what replaces it. */
@Composable
private fun BottomStack(vm: ThreadViewModel, state: ThreadState, scope: ThreadScope, focus: FocusRequester) {
    val feed by vm.feed.state.collectAsStateWithLifecycle()
    Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
        Column(Modifier.widthIn(max = FeedColumn).fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) { Slot(scope, ThreadSlot.AboveComposer) }
        val bar = LocalAreas.current.composerBar(scope)
        Box(Modifier.widthIn(max = FeedColumn).fillMaxWidth()) {
            if (bar != null) bar.content(scope)
            else Composer(
                state.draft, state.sending, state.running && scope.catalog.canOperate, vm::onDraft, vm::send, vm::stop,
                placeholder = feed.status?.placeholder ?: stringResource(R.string.reply_placeholder),
                canSend = scope.catalog.canOperate, hasFiles = state.attachments.isNotEmpty(), focus = focus,
                top = { Slot(scope, ThreadSlot.ComposerTop) },
                leading = { SlotRow(scope, ThreadSlot.ComposerLeading) },
                trailing = { SlotRow(scope, ThreadSlot.ComposerTrailing) },
            )
        }
    }
}

/** The account of the thread, when its provider has several and it is not on the usual one. */
@Composable
private fun accountLabel(scope: ThreadScope): String? {
    val id = scope.state.thread?.providerInstanceId ?: return null
    val catalog = scope.catalog
    if (catalog.all.isEmpty()) return null
    val shell by scope.graph.repository.shell.collectAsStateWithLifecycle()
    val project = shell?.projects?.firstOrNull { it.id == scope.state.thread?.projectId }
    return remember(id, catalog, project) {
        val account = threadAccount(id, catalog.accounts, catalog.all.map { ProviderInstanceName(it.instanceId, it.label) }, System.currentTimeMillis())
        val usual = catalog.accounts.firstOrNull { it.instanceId == id }?.kind == "main" || id == project?.defaultProviderInstanceId
        account.label.takeIf { account.showsBadge && (account.deleted || !usual) }
    }
}

@Composable
internal fun Slot(scope: ThreadScope, slot: ThreadSlot) = LocalAreas.current.slot(slot).forEach { it.content(scope) }

@Composable
private fun SlotRow(scope: ThreadScope, slot: ThreadSlot) {
    val specs = LocalAreas.current.slot(slot)
    if (specs.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) { specs.forEach { it.content(scope) } }
}
