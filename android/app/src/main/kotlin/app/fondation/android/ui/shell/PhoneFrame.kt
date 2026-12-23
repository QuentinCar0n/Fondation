package app.fondation.android.ui.shell

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.FullScreenCover
import app.fondation.android.ui.theme.LocalMotion
import kotlinx.coroutines.flow.drop
import uniffi.fondation_client_core.navigationSections

private const val LIST_PAGE = 0
private const val HOME_PAGE = 1

/** Phone: one stack per tab, the tab bar under the lists, Settings as a sheet. */
@Composable
fun PhoneFrame(shell: ShellModel, state: ShellState) {
    val sections = rememberSetting { navigationSections(text(SettingKeys.HIDDEN_TABS)) }
    val tabs = remember(sections) { shell.visibleTabs() }
    LaunchedEffect(sections) { shell.applySections() }
    val holder = rememberSaveableStateHolder()
    holder.SaveableStateProvider(state.tab.name) {
        when (state.tab) {
            Tab.Chats, Tab.Settings -> ChatsStack(shell, state, tabs, hiddenAll = sections.isEmpty())
            Tab.PullRequests -> {
                BackToChats(shell, state.tab, state.pullRequests.isEmpty())
                val navigator = remember(shell) { StackNavigator(shell, StackId.PullRequests) }
                WithTabBar(tabs, state.tab, shell::select) {
                    StackHost(Route.PullRequestList, state.pullRequests, navigator, navigator::back, rootContent = { ReviewPage(navigator) })
                }
            }
            Tab.Usage -> {
                BackToChats(shell, state.tab, state.usage.isEmpty())
                val navigator = remember(shell) { StackNavigator(shell, StackId.Usage) }
                WithTabBar(tabs, state.tab, shell::select) { StackHost(Route.Usage, state.usage, navigator, navigator::back) }
            }
        }
    }
    if (state.settingsOpen) SettingsSheet(shell, state)
}

@Composable
private fun ChatsStack(shell: ShellModel, state: ShellState, tabs: List<Tab>, hiddenAll: Boolean) {
    val navigator = remember(shell) { StackNavigator(shell, StackId.Chats) }
    StackHost(
        Route.ChatsRoot, state.chats.dropWhile { it == Route.ChatsList }, navigator, navigator::back,
        rootContent = { if (hiddenAll) NoSections { shell.openSettings("Navigation tabs") } else ChatsPager(shell, navigator, tabs) },
    )
}

/**
 * The new chat screen and, at its left, the full list with the tab bar. The state decides the
 * page; a swipe that settles tells the state. Back on the list returns to the new chat.
 */
@Composable
private fun ChatsPager(shell: ShellModel, navigator: Navigator, tabs: List<Tab>) {
    // Not the state given to the frame: this page stays composed under a thread.
    val state by shell.state.collectAsStateWithLifecycle()
    val listOpen by rememberUpdatedState(state.listOpen)
    val pager = rememberPagerState(if (state.listOpen) LIST_PAGE else HOME_PAGE) { 2 }
    val motion = LocalMotion.current
    LaunchedEffect(state.listOpen) {
        val page = if (state.listOpen) LIST_PAGE else HOME_PAGE
        if (pager.currentPage != page || pager.currentPageOffsetFraction != 0f) pager.animateScrollToPage(page, animationSpec = motion.panel())
    }
    LaunchedEffect(pager) {
        snapshotFlow { pager.settledPage }.drop(1).collect { page -> if ((page == LIST_PAGE) != listOpen) shell.setListOpen(page == LIST_PAGE) }
    }
    BackHandler(state.listOpen) { shell.setListOpen(false) }
    HorizontalPager(pager, Modifier.fillMaxSize(), beyondViewportPageCount = 1) { page ->
        if (page == HOME_PAGE) RouteContent(Route.ChatsRoot, navigator)
        else WithTabBar(tabs, Tab.Chats, shell::select) { RouteContent(Route.ChatsList, navigator) }
    }
}

/** Settings over the app: the home, then its pages, all with one close button. */
@Composable
private fun SettingsSheet(shell: ShellModel, state: ShellState) {
    val navigator = remember(shell) { StackNavigator(shell, StackId.Settings) }
    val back = { if (state.settings.isEmpty()) shell.closeSettings() else navigator.back() }
    FullScreenCover(back) {
        BackHandler(onBack = back)
        StackHost(Route.Settings, state.settings, navigator, back, rootContent = { SettingsHomeFrame(navigator, shell::closeSettings) })
    }
}
