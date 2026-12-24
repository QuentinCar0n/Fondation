package app.fondation.android.ui.home

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.SearchField
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.ToggleRow
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch

/** "Branch": the checkout of the project or a worktree of its own, and the branch it starts from. */
@Composable
fun BranchSheet(place: NewChatPlace, onClose: () -> Unit) {
    val state by place.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val c = Fondation.colors
    var query by rememberSaveable { mutableStateOf("") }
    val tree = state.draft.worktree
    val branches = remember(state, query) { state.branches(query) }
    LaunchedEffect(state.project?.id) { state.project?.id?.let { place.readGit(it) } }
    Column(Modifier.fillMaxSize()) {
        SheetHeader(stringResource(if (tree) R.string.home_base_branch else R.string.title_branch), leading = { LinkButton(stringResource(R.string.close), onClose, weight = FontWeight.Normal) })
        Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().align(Alignment.CenterHorizontally).padding(horizontal = 16.dp)) {
            SearchField(query, { query = it }, stringResource(R.string.home_find_branch), minHeight = 40)
            LazyColumn(Modifier.fillMaxSize().padding(top = 16.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
                item("workspace") {
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        GroupedCard {
                            ToggleRow(stringResource(R.string.home_new_worktree), tree, place::setWorktree)
                            if (tree) { RowSeparator(inset = 16); ToggleRow(stringResource(R.string.home_from_remote), state.draft.startFromRemote, place::setFromRemote) }
                        }
                        Text(stringResource(if (tree) R.string.home_worktree_footer else R.string.home_checkout_footer), Modifier.padding(horizontal = 16.dp), style = Type.dynamic(13), color = c.muted)
                    }
                }
                item("branches") {
                    GroupedCard {
                        if (branches.rows.isEmpty()) Text(
                            stringResource(if (state.refsJson == null) R.string.home_loading_branches else if (query.isBlank()) R.string.home_no_branches else R.string.home_no_match),
                            Modifier.padding(16.dp), style = Type.scaled(16), color = c.muted,
                        )
                        branches.rows.forEachIndexed { i, b ->
                            if (i > 0) RowSeparator(inset = 56)
                            Row(
                                Modifier.fillMaxWidth().pressable({ scope.launch { if (place.pick(b.name)) onClose() } }, enabled = state.switching == null)
                                    .semantics(mergeDescendants = true) { selected = b.selected }.heightIn(min = 48.dp).padding(horizontal = 16.dp, vertical = 9.dp),
                                Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
                            ) {
                                Symbol(Sym.Branch, 16, tint = c.muted)
                                Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                                    Text(b.name, style = Type.scaled(16), color = c.fg)
                                    b.badge?.let { Text(it.uppercase(), style = Type.scaled(11, FontWeight.Medium), color = c.muted) }
                                }
                                if (state.switching == b.name) Spinner(size = 16) else if (b.selected) Symbol(Sym.Check, 15, tint = c.primary)
                            }
                        }
                    }
                }
                item("end") { Box(Modifier.heightIn(min = 24.dp)) }
            }
        }
    }
    state.failure?.let { InfoAlert(stringResource(R.string.home_switch_failed), it, place::failureSeen) }
}

/** "Repositories": which ones the worktree holds. Each change is saved at once. */
@Composable
fun RepositoriesSheet(place: NewChatPlace, onClose: () -> Unit) {
    val state by place.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val c = Fondation.colors
    val list = state.repositories
    val selection = state.selection
    fun save(paths: List<String>) { scope.launch { place.setRepositories(paths) } }
    Column(Modifier.fillMaxSize()) {
        SheetHeader(stringResource(R.string.title_repositories), leading = { LinkButton(stringResource(R.string.close), onClose, weight = FontWeight.Normal) })
        if (list.isNullOrEmpty() || selection == null) return Column(Modifier.fillMaxSize().padding(16.dp), Arrangement.spacedBy(12.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
            if (list == null) Spinner()
            Text(stringResource(if (list == null) R.string.home_loading_repositories else R.string.home_no_repositories), style = Type.scaled(14), color = c.muted, textAlign = TextAlign.Center)
        }
        LazyColumn(Modifier.widthIn(max = 640.dp).fillMaxWidth().align(Alignment.CenterHorizontally).padding(horizontal = 16.dp)) {
            item("head") {
                Column(Modifier.padding(vertical = 12.dp), Arrangement.spacedBy(10.dp)) {
                    Text(stringResource(if (selection.needsChoice) R.string.home_choose_repositories else R.string.home_own_worktree), style = Type.scaled(13), color = c.muted)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        SmallCapsule(stringResource(R.string.home_select_all), selection.selected.size != list.size) { save(list.map { it.repositoryPath }) }
                        SmallCapsule(stringResource(R.string.home_select_none), selection.needsChoice || selection.selected.isNotEmpty()) { save(emptyList()) }
                    }
                }
            }
            items(list, key = { it.repositoryPath }) { r ->
                val on = r.repositoryPath in selection.selected
                val said = stringResource(if (on) R.string.home_checked else R.string.home_unchecked)
                ListRow(
                    r.name, Modifier.semantics { stateDescription = said }, detail = r.relativePath.takeIf { it != r.name }, symbol = Sym.Folder,
                    onClick = { save(list.map { it.repositoryPath }.filter { (it == r.repositoryPath) != (it in selection.selected) }) },
                    trailing = { Symbol(if (on) Sym.CheckCircleFilled else Sym.Unchecked, 18, tint = if (on) c.primary else c.muted) },
                )
            }
        }
    }
    if (state.repositoriesFailed) InfoAlert(stringResource(R.string.home_repositories_failed), stringResource(R.string.try_again), place::failureSeen)
}
