package app.fondation.android.ui.chats

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewModelScope
import app.fondation.android.R
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import app.fondation.android.data.uiError
import app.fondation.android.data.userText
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.ProjectIcon
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.SearchField
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.relativeAge
import uniffi.fondation_client_core.threadList

data class ArchivedChat(val id: String, val title: String, val age: String, val branch: String?)
data class ArchivedGroup(val projectId: String, val name: String, val chats: List<ArchivedChat>)

data class ArchiveState(
    /** Null: nothing was read yet. */
    val groups: List<ArchivedGroup>? = null,
    val machine: String = "",
    val query: String = "",
    val oldestFirst: Boolean = false,
    val busy: Boolean = false,
    /** Why the last read failed. */
    val failure: String? = null,
    /** Title and text of an action the machine refused. */
    val refused: Pair<Int, String>? = null,
)

class ArchivedChatsViewModel(private val repo: FondationRepository, private val api: DaemonApi, private val now: () -> Long = System::currentTimeMillis) : ViewModel() {
    private data class Local(
        val threads: List<ThreadView>? = null, val query: String = "", val oldestFirst: Boolean = false, val busy: Boolean = false,
        val failure: String? = null, val refused: Pair<Int, String>? = null,
    )

    private val actions = ChatActions(api)
    private val local = MutableStateFlow(Local())

    val state: StateFlow<ArchiveState> = combine(repo.shell, local) { shell, l ->
        val names = shell?.projects.orEmpty().associate { it.id to it.name }
        val at = { t: ThreadView -> t.archivedAtMs ?: t.updatedAtMs }
        val shown = l.threads?.filter { it.title.contains(l.query.trim(), ignoreCase = true) }?.sortedBy(at)?.let { if (l.oldestFirst) it else it.reversed() }
        val groups = shown?.groupBy { it.projectId.orEmpty() }?.map { (id, list) ->
            ArchivedGroup(id, names[id] ?: id, list.map { ArchivedChat(it.id, it.title, relativeAge(at(it), now()), it.branch) })
        }
        ArchiveState(groups, shell?.environmentName.orEmpty(), l.query, l.oldestFirst, l.busy, l.failure, l.refused)
    }.stateIn(viewModelScope, SharingStarted.Eagerly, ArchiveState())

    init { refresh() }

    fun refresh() {
        if (local.value.busy) return
        local.update { it.copy(busy = true) }
        viewModelScope.launch { load() }
    }

    private suspend fun load() {
        val machine = repo.shell.value?.environmentName?.ifBlank { null } ?: "This machine"
        val answer = api.get("/api/threads/archived")
        val a = answer.getOrNull()
        local.update {
            if (a?.ok == true) it.copy(threads = threadList(a.body), busy = false, failure = null)
            else it.copy(busy = false, failure = "$machine: " + if (a != null) "HTTP ${a.status}" else answer.exceptionOrNull()?.uiError.text())
        }
    }

    private fun UiError?.text() = (this as? UiError.Other)?.userText() ?: "Check the connection and try again."

    fun search(text: String) = local.update { it.copy(query = text) }
    fun sort(oldestFirst: Boolean) = local.update { it.copy(oldestFirst = oldestFirst) }
    fun refusalSeen() = local.update { it.copy(refused = null) }

    fun unarchive(id: String) = act(id, R.string.archive_unarchive_failed) { actions.archive(listOf(id), false).failures }
    fun delete(id: String) = act(id, R.string.archive_delete_failed) { actions.delete(listOf(id)) }

    private fun act(id: String, title: Int, run: suspend () -> Map<String, String>) {
        viewModelScope.launch {
            val failure = run()[id]
            if (failure == null) repo.call { refreshShell() }
            load()
            if (failure != null) local.update { it.copy(refused = title to failure) }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ArchivedChatsScreen(viewModel: ArchivedChatsViewModel, onBack: (() -> Unit)?) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val c = Fondation.colors
    var deleting by remember { mutableStateOf<ArchivedChat?>(null) }
    var options by remember { mutableStateOf(false) }
    val newest = stringResource(R.string.archive_newest)
    val oldest = stringResource(R.string.archive_oldest)
    val refresh = stringResource(R.string.archive_refresh)
    FondationPage(
        onBack = onBack, title = { PageTitle(stringResource(R.string.title_archived_chats)) },
        bottom = {
            Row(Modifier.align(Alignment.Center).widthIn(max = 640.dp).padding(horizontal = 24.dp, vertical = 8.dp), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
                Box {
                    RoundBarButton(Sym.Filter, stringResource(R.string.archive_options), { options = true }, selected = state.oldestFirst)
                    PagedMenu(options, { options = false }) {
                        listOf(
                            MenuItem(newest, Sym.Check.takeIf { !state.oldestFirst }) { viewModel.sort(false) }, MenuItem(oldest, Sym.Check.takeIf { state.oldestFirst }) { viewModel.sort(true) },
                            MenuItem(refresh, Sym.Refresh, run = viewModel::refresh),
                        )
                    }
                }
                SearchField(state.query, viewModel::search, stringResource(R.string.search), Modifier.weight(1f))
            }
        },
    ) { padding ->
        PullToRefreshBox(state.busy && state.groups != null, viewModel::refresh, Modifier.fillMaxSize()) {
            LazyColumn(Modifier.fillMaxSize(), contentPadding = padding, verticalArrangement = Arrangement.spacedBy(20.dp)) {
                state.failure?.let { item("failure") { LoadFailure(it, viewModel::refresh) } }
                val groups = state.groups
                when {
                    groups == null -> if (state.failure == null) item("loading") {
                        Column(Modifier.fillMaxWidth().padding(vertical = 64.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
                            Spinner()
                            Text(stringResource(R.string.archive_loading), style = Type.scaled(14), color = c.muted)
                        }
                    }
                    groups.isEmpty() && state.failure == null -> item("empty") {
                        val filtered = state.query.isNotBlank()
                        Column(Modifier.fillMaxWidth().padding(horizontal = 40.dp, vertical = 64.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
                            Symbol(Sym.Archive, 30, tint = c.tertiary)
                            Text(stringResource(if (filtered) R.string.archive_no_match else R.string.archive_empty), style = Type.scaled(18, FontWeight.SemiBold), color = c.fg)
                            Text(stringResource(if (filtered) R.string.archive_no_match_detail else R.string.archive_empty_detail), style = Type.scaled(14), color = c.muted)
                        }
                    }
                    else -> items(groups, { it.projectId }) { g -> Group(g, state.machine, viewModel::unarchive) { deleting = it } }
                }
            }
        }
    }
    deleting?.let { chat ->
        FondationAlert(
            stringResource(R.string.archive_delete), chat.title, { deleting = null },
            listOf(AlertButton(stringResource(R.string.chats_delete), destructive = true) { viewModel.delete(chat.id) }), stringResource(R.string.cancel),
        )
    }
    state.refused?.let { (title, text) -> InfoAlert(stringResource(title), text, viewModel::refusalSeen) }
}

@Composable
private fun LoadFailure(message: String, onRetry: () -> Unit) {
    val c = Fondation.colors
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp).background(c.danger.copy(alpha = 0.1f), Shapes.card).border(1.dp, c.danger.copy(alpha = 0.35f), Shapes.card).padding(16.dp),
        Arrangement.spacedBy(8.dp),
    ) {
        Text(stringResource(R.string.chats_archive_load_failed), style = Type.scaled(16, FontWeight.Bold), color = c.danger)
        Text(message, style = Type.scaled(14), color = c.muted)
        CapsuleButton(stringResource(R.string.try_again), onRetry, kind = ButtonKind.Secondary, size = 15)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun Group(g: ArchivedGroup, machine: String, onUnarchive: (String) -> Unit, onDelete: (ArchivedChat) -> Unit) {
    val c = Fondation.colors
    val unarchive = stringResource(R.string.chats_unarchive)
    val delete = stringResource(R.string.chats_delete)
    val hint = stringResource(R.string.archive_row_hint)
    Column(Modifier.padding(horizontal = 16.dp), Arrangement.spacedBy(8.dp)) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            ProjectIcon(g.name, 18.dp, projectId = g.projectId)
            Text(g.name.uppercase(), Modifier.weight(1f), style = Type.scaled(12, FontWeight.Medium), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Symbol(Sym.Computer, 11, tint = c.tertiary)
            Text(machine, style = Type.scaled(11), color = c.tertiary, maxLines = 1)
        }
        GroupedCard {
            g.chats.forEachIndexed { i, chat ->
                if (i > 0) RowSeparator()
                var menu by remember { mutableStateOf(false) }
                Box {
                    Row(
                        Modifier.fillMaxWidth().combinedClickable(onLongClick = { menu = true }) { menu = true }.semantics(mergeDescendants = true) {
                            onClick(hint) { menu = true; true }
                            customActions = listOf(CustomAccessibilityAction("$unarchive ${chat.title}") { onUnarchive(chat.id); true }, CustomAccessibilityAction(delete) { onDelete(chat); true })
                        }.padding(horizontal = 14.dp, vertical = 10.dp),
                        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
                    ) {
                        Box(Modifier.size(30.dp).background(c.chip, RoundedCornerShape(8.dp)), Alignment.Center) { Symbol(Sym.Archive, 14, tint = c.muted) }
                        Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                            Text(chat.title.ifBlank { stringResource(R.string.untitled_thread) }, style = Type.scaled(16, FontWeight.Bold), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                                Symbol(Sym.Branch, 10, tint = c.tertiary)
                                Text(
                                    listOfNotNull(machine.ifBlank { null }, chat.branch).joinToString(" · "), style = Type.scaled(11, design = FontDesign.Monospaced), color = c.tertiary,
                                    maxLines = 1, overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                        Text(chat.age, style = Type.scaled(12).tabular(), color = c.tertiary)
                    }
                    PagedMenu(menu, { menu = false }) { listOf(MenuItem(unarchive, Sym.Undo) { onUnarchive(chat.id) }, MenuItem(delete, Sym.Delete, destructive = true) { onDelete(chat) }) }
                }
            }
        }
    }
}
