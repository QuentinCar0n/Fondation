package app.fondation.android.ui.shell

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.EmptyState
import app.fondation.android.ui.components.LocalHeaderExtras
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import uniffi.fondation_client_core.navigationSections

/** The page open in the detail column: a row of the sidebar compares itself to it. */
val LocalSelectedDetail = compositionLocalOf<Route?> { null }

/** Tablet: the tabs at the left, then a list and its detail side by side. */
@Composable
fun TabletFrame(shell: ShellModel, state: ShellState) {
    val sections = rememberSetting { navigationSections(text(SettingKeys.HIDDEN_TABS)) }
    val tabs = remember(sections, shell.tablet) { shell.visibleTabs().let { if (Tab.Settings in it) it else it + Tab.Settings } }
    LaunchedEffect(sections) { shell.applySections() }
    val holder = rememberSaveableStateHolder()
    Row(Modifier.fillMaxSize()) {
        TabletRail(tabs, state.tab, shell::select)
        Box(Modifier.weight(1f).fillMaxHeight().consumeWindowInsets(WindowInsets.safeDrawing.only(WindowInsetsSides.Start))) {
            holder.SaveableStateProvider(state.tab.name) {
                when (state.tab) {
                    Tab.Chats -> if (sections.isEmpty()) NoSections { shell.openSettings("Navigation tabs") } else ChatsColumns(shell, state)
                    Tab.PullRequests -> {
                        BackToChats(shell, state.tab, state.pullRequests.isEmpty())
                        val issues = rememberSetting { showsIssues() }
                        val kind = if (issues) DetailKind.Issues else DetailKind.PullRequests
                        TwoColumns(shell, StackId.PullRequests, state.pullRequests, kind) { navigator ->
                            ReviewPage(navigator, onSectionChange = { shell.popToRoot(StackId.PullRequests) })
                        }
                    }
                    Tab.Usage -> {
                        BackToChats(shell, state.tab, state.usage.isEmpty())
                        val navigator = remember(shell) { StackNavigator(shell, StackId.Usage) }
                        StackHost(Route.Usage, state.usage, navigator, navigator::back)
                    }
                    Tab.Settings -> {
                        BackToChats(shell, state.tab, state.settings.isEmpty())
                        TwoColumns(shell, StackId.Settings, state.settings, DetailKind.Settings) { navigator -> SettingsHomeFrame(navigator, onClose = null) }
                    }
                }
            }
        }
    }
}

/** Chats: the list is always there, the detail starts on a thread, a draft or the new chat screen. */
@Composable
private fun ChatsColumns(shell: ShellModel, state: ShellState) {
    val navigator = remember(shell) { StackNavigator(shell, StackId.Chats, columns = true) }
    val pages = state.chats.filter { it != Route.ChatsList }
    val root = state.selection ?: Route.ChatsRoot
    val pushed = if (state.selection != null) pages.drop(1) else pages
    BackHandler(pushed.isEmpty() && state.selection != null) { shell.popToRoot(StackId.Chats) }
    BoxWithConstraints {
        // The iPad's column: 320 when there is room, never under 280.
        val list = (maxWidth * 0.36f).coerceIn(Dimens.sidebarMin, Dimens.sidebar)
        Row(Modifier.fillMaxSize()) {
            Box(Modifier.width(list).fillMaxHeight()) {
                RenderGuard("sidebar", stringResource(R.string.sidebar_failed), stringResource(R.string.open_settings), { shell.openSettings() }) {
                    CompositionLocalProvider(LocalSelectedDetail provides state.selection) { RouteContent(Route.ChatsList, navigator) }
                }
            }
            VerticalDivider(thickness = 0.5.dp, color = Fondation.colors.border)
            Box(Modifier.weight(1f).fillMaxHeight().background(Fondation.colors.screen)) {
                androidx.compose.runtime.key(root) {
                    StackHost(root, pushed, navigator, navigator::back, rootContent = { ChatsDetail(shell, root, navigator) })
                }
            }
        }
    }
}

@Composable
private fun ChatsDetail(shell: ShellModel, root: Route, navigator: Navigator) {
    val state by shell.state.collectAsStateWithLifecycle()
    val graph = LocalGraph.current
    val gone = state.lastUnavailable
    if (root != Route.ChatsRoot) {
        RouteContent(root, navigator)
    } else if (gone != null) {
        ThreadNotFound(graph)
    } else {
        val share by graph.share.current.collectAsStateWithLifecycle()
        if (share != null) RouteContent(Route.ChooseProject, navigator)
        else Box(Modifier.fillMaxSize(), Alignment.TopCenter) {
            Box(Modifier.widthIn(max = Dimens.homeMaxWidth).fillMaxHeight()) { RouteContent(Route.ChatsRoot, navigator) }
        }
    }
}

/** The machine does not know the thread. The thread area adds the other reasons and their actions. */
@Composable
fun ThreadNotFound(graph: app.fondation.android.AppGraph) {
    val shell by graph.repository.shell.collectAsStateWithLifecycle()
    EmptyState(
        stringResource(R.string.thread_not_found), Modifier.background(Fondation.colors.screen).safeDrawingPadding(),
        message = stringResource(R.string.thread_not_found_detail, shell?.environmentName?.ifBlank { null } ?: stringResource(R.string.this_device)),
    )
}

/**
 * A list of 320 dp and its detail. The button of the detail hides the list; on a page pushed in
 * the detail it stands in the header, after Back, so it never covers the title.
 */
@Composable
private fun TwoColumns(shell: ShellModel, id: StackId, stack: List<Route>, empty: DetailKind, list: @Composable (Navigator) -> Unit) {
    val settings = LocalSettings.current
    val visible = rememberSetting { bool(SettingKeys.SIDEBAR_VISIBLE) }
    val motion = LocalMotion.current
    val sidebar = remember(shell, id) { StackNavigator(shell, id, columns = true) }
    val detail = remember(shell, id) { StackNavigator(shell, id) }
    BoxWithConstraints {
        val wide = maxWidth >= Dimens.wideWindow
        val toggle: @Composable () -> Unit = {
            RoundBarButton(
                if (visible && wide) Sym.Maximize else Sym.SidebarLeft,
                stringResource(if (!visible) R.string.show_sidebar else if (wide) R.string.maximize_content else R.string.hide_sidebar),
                { settings.set(SettingKeys.SIDEBAR_VISIBLE, !visible) }, size = 16,
            )
        }
        Row(Modifier.fillMaxSize()) {
            AnimatedVisibility(visible, enter = expandHorizontally(motion.snappy()), exit = shrinkHorizontally(motion.snappy())) {
                Row(Modifier.width(Dimens.sidebar)) {
                    Box(Modifier.weight(1f)) {
                        CompositionLocalProvider(LocalSelectedDetail provides stack.firstOrNull()) { list(sidebar) }
                    }
                    VerticalDivider(thickness = 0.5.dp, color = Fondation.colors.border)
                }
            }
            Box(Modifier.weight(1f).fillMaxHeight()) {
                val first = stack.firstOrNull()
                val extras: @Composable RowScope.() -> Unit = { toggle() }
                if (first == null) {
                    EmptyDetail(empty)
                    Box(Modifier.safeDrawingPadding().padding(start = 12.dp, top = 6.dp)) { toggle() }
                } else CompositionLocalProvider(LocalHeaderExtras provides extras) {
                    // The page chosen in the list is the root of the detail: Back on it clears the choice.
                    androidx.compose.runtime.key(first) { StackHost(first, stack.drop(1), detail, detail::back) }
                    BackHandler(stack.size == 1) { detail.back() }
                }
            }
        }
    }
}
