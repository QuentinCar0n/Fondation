package app.fondation.android.ui.chats

import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.BrandTitle
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.NewChatButton
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.StatusLabel
import app.fondation.android.ui.components.Status
import app.fondation.android.ui.shell.LocalSelectedDetail
import app.fondation.android.ui.shell.LocalTabBarHeight
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.MenuButton
import app.fondation.android.ui.thread.ThreadMenuEntry

/** The full list of the phone, and the sidebar of the tablet (with its project filter). */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChatsScreen(viewModel: ChatsViewModel, navigator: Navigator, modifier: Modifier = Modifier) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val shellState by navigator.shell.state.collectAsStateWithLifecycle()
    val tablet = LocalTablet.current
    val selected = (LocalSelectedDetail.current as? Route.Thread)?.threadId
    val filter = shellState.projectFilter.takeIf { tablet }
    val groups = if (filter == null) state.groups else state.groups.filter { it.project.id == filter }
    FondationPage(
        modifier,
        title = { BrandTitle() },
        leading = { if (!tablet) RoundBarButton(Sym.Account, stringResource(R.string.settings), { navigator.shell.openSettings() }, size = 19) },
        actions = {
            if (tablet) ProjectFilter(state, filter) { navigator.shell.filterProject(it) }
            NewChatButton({ navigator.shell.compose() })
        },
    ) { padding ->
        val direction = LocalLayoutDirection.current
        PullToRefreshBox(state.refreshing, viewModel::refresh, Modifier.fillMaxSize()) {
            LazyColumn(
                Modifier.fillMaxSize(),
                contentPadding = PaddingValues(
                    start = padding.calculateStartPadding(direction), end = padding.calculateEndPadding(direction),
                    top = padding.calculateTopPadding(), bottom = padding.calculateBottomPadding() + LocalTabBarHeight.current + 12.dp,
                ),
            ) {
                if (groups.isEmpty()) item { Text(stringResource(R.string.no_threads_yet), Modifier.padding(16.dp), style = Type.scaled(14), color = Fondation.colors.muted) }
                groups.forEach { group ->
                    item(key = "p:${group.project.id}") {
                        Text(
                            group.project.name, Modifier.padding(start = 16.dp, top = 16.dp, end = 16.dp, bottom = 4.dp).semantics { heading() },
                            style = Type.scaled(15, FontWeight.SemiBold), color = Fondation.colors.muted,
                        )
                    }
                    items(group.threads, key = { it.id }) { t ->
                        ListRow(
                            t.title.ifBlank { stringResource(R.string.untitled_thread) }, selected = t.id == selected, onClick = { navigator.openThread(t.id) },
                            trailing = {
                                when (badgeFor(t.status)) {
                                    ThreadBadge.RUNNING -> StatusLabel(Status.Working)
                                    ThreadBadge.WAITING -> StatusLabel(Status.NeedsYou)
                                    ThreadBadge.NONE -> {}
                                }
                            },
                        )
                    }
                }
            }
        }
    }
}

/** "All chats" and the eight projects used last. A filtered project out of the eight stays in the list. */
@Composable
private fun ProjectFilter(state: ChatsState, filter: String?, onFilter: (String?) -> Unit) {
    val all = stringResource(R.string.all_chats)
    val recent = state.recentProjects.take(8)
    val shown = recent + state.recentProjects.filter { it.id == filter && it !in recent }
    val title = state.recentProjects.firstOrNull { it.id == filter }?.name ?: all
    val entries = listOf(ThreadMenuEntry(all, Sym.Check.takeIf { filter == null }) { onFilter(null) }) +
        shown.map { p -> ThreadMenuEntry(p.name, Sym.Check.takeIf { filter == p.id }) { onFilter(p.id) } }
    MenuButton(Sym.Filter, stringResource(R.string.project_filter, title), listOf(entries))
}
