package app.fondation.android.ui.chats

import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.symbols.Sym

/** Projects of the menu; the one in use is added when it is not among them. */
private const val FILTER_PROJECTS = 8

/** The project whose chats the sidebar of a tablet shows: the latest used ones. */
@Composable
fun ProjectFilterButton(ctl: ChatsController) {
    val projects = ctl.state.list?.projects.orEmpty()
    if (projects.isEmpty()) return
    val chosen = projects.firstOrNull { it.id == ctl.state.projectFilter }
    val all = stringResource(R.string.chats_filter_all)
    var open by remember { mutableStateOf(false) }
    Box {
        RoundBarButton(Sym.Filter, stringResource(R.string.chats_filter_named, chosen?.name ?: all), { open = true })
        PagedMenu(open, { open = false }) {
            val listed = projects.take(FILTER_PROJECTS).let { l -> if (chosen == null || chosen in l) l else l + chosen }
            listOf(MenuItem(all, Sym.Check.takeIf { chosen == null }) { ctl.filter(null) }) + listed.map { p -> MenuItem(p.name, Sym.Check.takeIf { p == chosen }) { ctl.filter(p.id) } }
        }
    }
}

/** The last searches, in the advanced mode, once there is one. */
@Composable
fun HistoryButton(ctl: ChatsController) {
    if (!ctl.state.advanced || ctl.viewModel.history().isEmpty()) return
    val clear = stringResource(R.string.chats_clear_history)
    var open by remember { mutableStateOf(false) }
    Box {
        RoundBarButton(Sym.Clock, stringResource(R.string.chats_recent_searches), { open = true })
        PagedMenu(open, { open = false }) { ctl.viewModel.history().map { q -> MenuItem(q) { ctl.openSearch(); ctl.viewModel.search(q) } } + MenuItem(clear, destructive = true, run = ctl.viewModel::clearHistory) }
    }
}
