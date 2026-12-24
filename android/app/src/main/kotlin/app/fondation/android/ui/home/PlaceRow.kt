package app.fondation.android.ui.home

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.ui.chats.MenuItem
import app.fondation.android.ui.chats.PagedMenu
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type

/** The computer and the branch of a new chat, for the "+" menu of a phone. Empty: nothing to choose. */
@Composable
fun placeItems(graph: AppGraph, place: PlaceState, branch: String, navigator: Navigator): List<MenuItem> {
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val machine = book.current?.label.orEmpty()
    val computer = stringResource(R.string.home_computer)
    val named = if (book.connected) machine else stringResource(R.string.home_offline, machine)
    val tree = place.draft.worktree
    val title = stringResource(if (tree) R.string.home_base_branch else R.string.title_branch)
    val from = if (tree) stringResource(R.string.home_new_worktree_from, branch.removePrefix("From ")) else branch
    val project = place.project
    return buildList {
        if (book.saved.size > 1) add(MenuItem(computer, Sym.Computer, detail = named) { navigator.open(Route.EnvironmentPicker) })
        if (project != null && place.hasBranches) add(MenuItem(title, if (tree) Sym.FolderAdd else Sym.Branch, detail = from) { navigator.open(Route.BranchPicker(project.id)) })
    }
}

/** The "+" of a phone while the composer has no menu of its own. */
@Composable
fun PlaceMenu(graph: AppGraph, place: PlaceState, branch: String, navigator: Navigator) {
    if (LocalTablet.current) return
    val items = placeItems(graph, place, branch, navigator)
    if (items.isEmpty()) return
    var open by remember { mutableStateOf(false) }
    Box {
        SymbolButton(Sym.Add, stringResource(R.string.home_place), { open = true }, size = 18, box = 44)
        PagedMenu(open, { open = false }) { items }
    }
}

/** The same choices as chips under the composer of a tablet, with the project and the repositories. */
@Composable
fun PlaceRow(graph: AppGraph, home: HomeState, place: PlaceState, branch: String, navigator: Navigator, onPick: (String?) -> Unit) {
    val c = Fondation.colors
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val project = place.project
    val tree = place.draft.worktree
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
        var open by remember { mutableStateOf(false) }
        val none = stringResource(R.string.no_project)
        Box {
            PlaceChip(Sym.Folder, home.project?.name ?: none, stringResource(R.string.home_project_named, home.project?.name ?: none), Sym.ExpandDown, stringResource(R.string.home_opens_projects)) { open = true }
            val items = projectItems(home.projects, onPick)
            PagedMenu(open, { open = false }) { items }
        }
        val machine = book.current?.label ?: stringResource(R.string.env_picker_title)
        PlaceChip(
            Sym.Computer, machine, stringResource(R.string.home_environment_spoken, machine, stringResource(if (book.connected) R.string.env_connected else R.string.env_offline)), dot = c.danger.takeIf { !book.connected },
        ) { navigator.open(Route.EnvironmentPicker) }
        if (project == null) return@Row
        if (!place.hasBranches) {
            if (place.selection != null) Text(stringResource(R.string.home_each_repository), Modifier.padding(horizontal = 8.dp), style = Type.scaled(14), color = c.muted, maxLines = 1)
            return@Row
        }
        val where = stringResource(if (tree) R.string.home_new_worktree else R.string.home_current_checkout)
        PlaceChip(if (tree) Sym.FolderAdd else Sym.Laptop, where, where, trailing = null, hint = stringResource(if (tree) R.string.home_to_checkout else R.string.home_to_worktree)) { graph.newChat.setWorktree(!tree) }
        PlaceChip(Sym.Branch, branch, stringResource(if (tree) R.string.home_base_branch_spoken else R.string.home_branch_spoken, branch)) { navigator.open(Route.BranchPicker(project.id)) }
        place.selection?.takeIf { tree }?.let { s ->
            PlaceChip(Sym.FolderAdd, s.label, stringResource(R.string.home_repositories_spoken, s.label), hint = stringResource(R.string.home_repositories_hint), ink = c.warning.takeIf { s.needsChoice }) { navigator.open(Route.Repositories(project.id)) }
        }
    }
}

@Composable
private fun PlaceChip(symbol: Sym, text: String, spoken: String, trailing: Sym? = Sym.Forward, hint: String? = null, dot: Color? = null, ink: Color? = null, onClick: () -> Unit) {
    val color = ink ?: Fondation.colors.fg.copy(alpha = 0.7f)
    Row(
        Modifier.pressable(onClick, label = hint).semantics(mergeDescendants = true) { contentDescription = spoken }.heightIn(min = 40.dp).padding(horizontal = 8.dp),
        Arrangement.spacedBy(5.dp), Alignment.CenterVertically,
    ) {
        Symbol(symbol, 12, tint = color)
        Text(text, style = Type.scaled(13, FontWeight.Medium), color = color, maxLines = 1)
        dot?.let { Box(Modifier.size(6.dp).background(it, CircleShape)) }
        trailing?.let { Symbol(it, 9, tint = color) }
    }
}
