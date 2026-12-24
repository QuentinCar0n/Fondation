package app.fondation.android.ui.chats

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.R
import app.fondation.android.data.UnsentTask
import app.fondation.android.ui.components.BrandTitle
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.FondationSheet
import app.fondation.android.ui.components.LocalToasts
import app.fondation.android.ui.components.NewChatButton
import app.fondation.android.ui.components.NotificationsButton
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.SearchField
import app.fondation.android.ui.components.SheetSize
import app.fondation.android.ui.components.ToastAction
import app.fondation.android.ui.shell.LocalSelectedDetail
import app.fondation.android.ui.shell.LocalTabBarHeight
import app.fondation.android.ui.composer.DraftKey
import app.fondation.android.ui.home.ListAccountButton
import app.fondation.android.ui.pairing.ConnectionChip
import app.fondation.android.ui.shell.LocalGraph
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.rememberHaptics

/** The full list of the phone, and the sidebar of the tablet. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChatsScreen(viewModel: ChatsViewModel, navigator: Navigator, modifier: Modifier = Modifier) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val shell by navigator.shell.state.collectAsStateWithLifecycle()
    val tablet = LocalTablet.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val graph = LocalGraph.current
    val toasts = LocalToasts.current
    val haptics = rememberHaptics()
    val keyboard = LocalSoftwareKeyboardController.current
    val opened = (LocalSelectedDetail.current as? Route.Thread)?.threadId
    val list = rememberLazyListState()
    val swipes = remember { SwipeState() }
    val focus = remember { FocusRequester() }
    var searching by rememberSaveable { mutableStateOf(false) }
    var ask by remember { mutableStateOf<ChatAsk?>(null) }
    val retry = stringResource(R.string.try_again)
    val account by graph.account.state.collectAsStateWithLifecycle()
    val unsent by graph.tasks.unsent.collectAsStateWithLifecycle()
    var discarding by remember { mutableStateOf<UnsentTask?>(null) }
    LaunchedEffect(shell.listOpen, shell.chats) { graph.tasks.refresh() }
    discarding?.let { t -> DiscardAlert(t, { discarding = null }) { graph.launch { if (t.task == null) drafts.of(DraftKey(null, t.projectId)).let { it.clear(it.content()) }; tasks.drop(t) } } }

    LaunchedEffect(shell.projectFilter) { viewModel.filterProject(shell.projectFilter) }
    LaunchedEffect(viewModel) {
        viewModel.events.collect { e ->
            when (e) {
                is ChatsEvent.Success -> toasts.success(e.title)
                is ChatsEvent.Failure -> {
                    haptics.play(HapticMoment.Failure)
                    toasts.failure(e.title, e.message, e.retry?.let { ToastAction(retry, it) })
                }
                is ChatsEvent.CloseThread -> if (navigator.shell.state.value.openThread in e.ids) navigator.shell.compose()
            }
        }
    }
    LaunchedEffect(viewModel, lifecycle) { lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { viewModel.watchPressure() } }
    // A row that moves away under the finger must not leave its buttons open.
    LaunchedEffect(list.isScrollInProgress) { if (list.isScrollInProgress) { swipes.open = null; keyboard?.hide() } }
    LaunchedEffect(searching) { if (searching) { list.scrollToItem(0); runCatching { focus.requestFocus() } } }
    fun closeSearch() { viewModel.rememberSearch(); viewModel.search(""); searching = false; keyboard?.hide() }
    BackHandler(state.selection != null) { viewModel.select(null) }
    BackHandler(searching && state.selection == null) { closeSearch() }

    val controller = ChatsController(viewModel, navigator, state, haptics, graph, { ask = it }) { searching = true }
    var underHeader by remember { mutableStateOf(0.dp) }
    val density = LocalDensity.current
    FondationPage(
        modifier,
        title = { if (tablet) BrandTitle() else Box(Modifier.weight(1f), Alignment.Center) { PageTitle(account.name ?: stringResource(R.string.product)) } },
        leading = {
            if (!tablet) {
                ListAccountButton(account) { if (account.loaded && !account.signedIn) navigator.open(Route.SignIn) else navigator.shell.openSettings() }
                NotificationsButton(0, { navigator.open(Route.NotificationInbox) })
            }
        },
        actions = {
            if (tablet) { ProjectFilterButton(controller); HistoryButton(controller) }
            if (tablet) RoundBarButton(if (searching) Sym.Close else Sym.Search, stringResource(if (searching) R.string.close_search else R.string.chats_search_threads), { if (searching) closeSearch() else searching = true })
            NewChatButton({ navigator.shell.compose() })
        },
        underHeader = {
            Column(Modifier.fillMaxWidth().onSizeChanged { underHeader = with(density) { it.height.toDp() } }) {
                if (searching) Box(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 16.dp)) { SearchField(state.query, viewModel::search, stringResource(if (tablet) R.string.search else R.string.chats_search_hint), minHeight = 44, focus = focus, onSearch = { viewModel.rememberSearch(); keyboard?.hide() }) }
                // The page of a list without any machine says it in its middle.
                if (state.shell != null) ConnectionChip(graph, navigator)
            }
        },
    ) { padding ->
        val direction = LocalLayoutDirection.current
        PullToRefreshBox(state.refreshing, viewModel::refresh, Modifier.fillMaxSize()) {
            // The rows of this composition: the list measures them again and again, they must not change under it.
            val shown = state
            val waiting = unsent.filter { state.projectFilter == null || it.projectId == state.projectFilter }.takeIf { state.shell != null && state.query.isBlank() && state.selection == null }.orEmpty()
            LazyColumn(
                Modifier.fillMaxSize(), list,
                contentPadding = PaddingValues(
                    start = padding.calculateStartPadding(direction), end = padding.calculateEndPadding(direction), top = padding.calculateTopPadding() + underHeader,
                    bottom = padding.calculateBottomPadding() + LocalTabBarHeight.current + if (state.selection != null || state.undo != null) 150.dp else 12.dp,
                ),
            ) {
                unsentTasks(waiting, controller, swipes) { discarding = it }
                chatsContent(shown, controller, swipes, tablet, opened)
            }
        }
        BottomBar(state, controller, Modifier.align(Alignment.BottomCenter).padding(bottom = padding.calculateBottomPadding() + LocalTabBarHeight.current + 12.dp))
    }
    ask?.let { ChatDialog(it, state, viewModel, { next -> ask = next }) { ask = null } }
}

@Composable
private fun BottomBar(state: ChatsState, controller: ChatsController, modifier: Modifier) {
    val motion = LocalMotion.current
    val selecting = state.selection != null
    val choices = snoozeChoices(androidx.compose.ui.platform.LocalContext.current)
    val plan = state.plan
    val vm = controller.viewModel
    val snooze = snoozeItems(choices, { controller.snooze(plan.snooze, it.untilMs) }, { controller.ask(ChatAsk.CustomSnooze(plan.snooze)) })
    val enter = if (motion.reduced) fadeIn(motion.fade()) else fadeIn(motion.fade()) + slideInVertically(motion.snappy()) { it }
    val exit = if (motion.reduced) fadeOut(motion.fade()) else fadeOut(motion.fade()) + slideOutVertically(motion.snappy()) { it }
    AnimatedVisibility(selecting, modifier, enter, exit) {
        val all = state.list?.selectableIds.orEmpty()
        SelectionBar(
            plan, all.isNotEmpty() && state.selection.orEmpty().containsAll(all),
            BulkActions(
                settle = { controller.swipeHaptic(); vm.settle(plan.settle) }, unsettle = { controller.swipeHaptic(); vm.unsettle(plan.unsettle) },
                wake = { controller.swipeHaptic(); vm.wake(plan.wake) }, snooze = { snooze }, pin = { controller.swipeHaptic(); vm.pin(plan.pin) },
                unpin = { controller.swipeHaptic(); vm.unpin(plan.unpin) }, regenerate = { vm.regenerateTitles(plan.all) }, markUnread = { vm.markUnread(plan.markUnread) },
                archive = { vm.archive(plan.archive) }, delete = { controller.ask(ChatAsk.DeleteMany(plan.all)) }, toggleAll = vm::toggleAll, cancel = { vm.select(null) },
            ),
        )
    }
    // The last notice stays drawn while the bar leaves.
    var shown by remember { mutableStateOf(state.undo) }
    if (state.undo != null) shown = state.undo
    AnimatedVisibility(!selecting && state.undo != null, modifier, enter, exit) { shown?.let { UndoBar(it, !state.advanced, vm::undo) } }
}

/** A question the list asks over itself. */
sealed interface ChatAsk {
    data class Rename(val id: String, val title: String) : ChatAsk
    data class Delete(val id: String, val title: String) : ChatAsk
    data class DeleteMany(val ids: List<String>) : ChatAsk
    data class Snooze(val id: String) : ChatAsk
    data class CustomSnooze(val ids: List<String>) : ChatAsk
    data object SnoozePast : ChatAsk
    data class RenameGroup(val name: String) : ChatAsk
    data class NewGroup(val threadId: String) : ChatAsk
    data class Ungroup(val name: String) : ChatAsk
}

@Composable
private fun ChatDialog(ask: ChatAsk, state: ChatsState, vm: ChatsViewModel, onAsk: (ChatAsk) -> Unit, onClose: () -> Unit) {
    val cancel = stringResource(R.string.cancel)
    val delete = stringResource(R.string.chats_delete)
    fun snooze(ids: List<String>, until: Long) { if (until > System.currentTimeMillis()) { onClose(); vm.snooze(ids, until) } else onAsk(ChatAsk.SnoozePast) }
    when (ask) {
        is ChatAsk.Rename -> TextAlert(stringResource(R.string.chats_rename_thread), stringResource(R.string.chats_thread_title), ask.title, stringResource(R.string.chats_rename), onClose) { vm.rename(ask.id, it) }
        is ChatAsk.Delete -> alert(stringResource(R.string.chats_delete_title, ask.title), stringResource(R.string.chats_delete_detail), delete, cancel, onClose) { vm.delete(listOf(ask.id)) }
        is ChatAsk.DeleteMany -> alert(
            if (ask.ids.size == 1) stringResource(R.string.chats_delete_one) else stringResource(R.string.chats_delete_many, ask.ids.size), stringResource(R.string.chats_delete_many_detail), delete, cancel, onClose,
        ) { vm.delete(ask.ids) }
        is ChatAsk.RenameGroup -> TextAlert(stringResource(R.string.chats_rename_group), stringResource(R.string.chats_group_name), ask.name, stringResource(R.string.chats_rename), onClose) { vm.renameGroup(ask.name, it) }
        is ChatAsk.NewGroup -> TextAlert(
            stringResource(R.string.chats_new_group), stringResource(R.string.chats_group_name), "", stringResource(R.string.chats_create), onClose, stringResource(R.string.chats_new_group_detail),
        ) { vm.newGroup(ask.threadId, it) }
        is ChatAsk.Ungroup -> alert(stringResource(R.string.chats_ungroup_title, ask.name), stringResource(R.string.chats_ungroup_detail), stringResource(R.string.chats_ungroup), cancel, onClose) { vm.ungroup(ask.name) }
        ChatAsk.SnoozePast -> app.fondation.android.ui.components.InfoAlert(stringResource(R.string.chats_snooze_past_title), stringResource(R.string.chats_snooze_past), onClose)
        is ChatAsk.CustomSnooze -> FondationSheet(onClose, size = SheetSize.Medium) { CustomSnooze({ snooze(ask.ids, it) }, onClose) }
        is ChatAsk.Snooze -> FondationSheet(onClose, size = SheetSize.Medium) {
            SnoozeSheet({ snooze(listOf(ask.id), it.untilMs) }, { onAsk(ChatAsk.CustomSnooze(listOf(ask.id))) }, onClose)
        }
    }
}

@Composable
private fun alert(title: String, message: String, confirm: String, cancel: String, onClose: () -> Unit, run: () -> Unit) =
    app.fondation.android.ui.components.FondationAlert(title, message, onClose, listOf(app.fondation.android.ui.components.AlertButton(confirm, destructive = true, run = run)), cancel)
