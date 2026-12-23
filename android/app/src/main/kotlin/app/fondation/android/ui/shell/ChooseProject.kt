package app.fondation.android.ui.shell

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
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
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LoadingCard
import app.fondation.android.ui.components.NO_PROJECT_ID
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.ProjectIcon
import app.fondation.android.ui.components.ProjectRow
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.SearchField
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.ProjectSortKey
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.ThreadSortKey
import uniffi.fondation_client_core.knownNoProject
import uniffi.fondation_client_core.noProjectId
import uniffi.fondation_client_core.orderProjectsByActivity

data class ChooseProjectState(
    val projects: List<ProjectView> = emptyList(),
    /** The machine has projects, but none matches the search. */
    val noMatch: Boolean = false,
    /** Nothing fresh came from the machine: an empty list proves nothing. */
    val loading: Boolean = true,
    val online: Boolean = false,
    val query: String = "",
    val refreshing: Boolean = false,
    val starting: Boolean = false,
    val failure: String? = null,
)

/** Projects for a new chat, the latest used first. The project without a project is its own row. */
class ChooseProjectViewModel(private val repo: FondationRepository, private val api: DaemonApi) : ViewModel() {
    private data class Local(val query: String = "", val refreshing: Boolean = false, val starting: Boolean = false, val failure: String? = null, val fresh: Boolean = false)

    private val local = MutableStateFlow(Local())
    private val chosen = Channel<String>(Channel.BUFFERED)
    /** The project a chat without a project goes in, once the machine named it. */
    val scratch = chosen.receiveAsFlow()

    val state: StateFlow<ChooseProjectState> = combine(repo.shell, repo.connection, local) { shell, connection, l ->
        val all = shell?.projects.orEmpty()
        val order = orderProjectsByActivity(
            all.map { ProjectSortKey(it.id, it.name, 0) },
            shell?.activeThreads.orEmpty().mapNotNull { t -> t.projectId?.let { ThreadSortKey(t.id, it, t.updatedAtMs, null, null) } },
        )
        val listed = order.mapNotNull { id -> all.firstOrNull { it.id == id } }.filter { it.id != NO_PROJECT_ID }
        val q = l.query.trim()
        val shown = listed.filter { q.isEmpty() || it.name.contains(q, ignoreCase = true) || it.rootPath.contains(q, ignoreCase = true) }
        val online = connection == ConnectionState.ONLINE
        ChooseProjectState(
            shown, noMatch = listed.isNotEmpty() && shown.isEmpty(), loading = shell == null || (listed.isEmpty() && !(online && l.fresh)), online = online,
            query = l.query, refreshing = l.refreshing, starting = l.starting, failure = l.failure,
        )
    }.stateIn(viewModelScope, SharingStarted.Eagerly, ChooseProjectState())

    fun onQuery(text: String) = local.update { it.copy(query = text) }

    fun refresh(byHand: Boolean = true) {
        if (byHand) local.update { it.copy(refreshing = true) }
        viewModelScope.launch {
            val answered = repo.call { refreshShell() }.isSuccess
            local.update { it.copy(refreshing = false, fresh = it.fresh || answered) }
        }
    }

    /** A chat without a project uses the machine's own project for it, made on demand. */
    fun startWithoutProject() {
        if (local.value.starting) return
        repo.shell.value?.projects?.map { it.id }?.let(::knownNoProject)?.let { chosen.trySend(it); return }
        local.update { it.copy(starting = true) }
        viewModelScope.launch {
            val answer = api.post("/api/shell/no-project")
            val id = answer.getOrNull()?.let { noProjectId(it.status.toUShort(), it.body) }
            val machine = repo.shell.value?.environmentName?.ifBlank { null } ?: "The machine"
            val failure = if (id != null) null else answer.fold(
                { it.body.trim().ifEmpty { "The folder for threads without a project could not be created (HTTP ${it.status})." } },
                { (it.uiError as? UiError.Other)?.userText() ?: "$machine could not be reached. Check that it is online, then try again." },
            )
            local.update { it.copy(starting = false, failure = failure) }
            if (id != null) chosen.send(id)
        }
    }

    fun failureSeen() = local.update { it.copy(failure = null) }
}

/** [share]: the line about what was shared with the app, when a share waits for a project. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChooseProjectScreen(viewModel: ChooseProjectViewModel, navigator: Navigator, onBack: (() -> Unit)?, share: String? = null, onChoose: (String) -> Unit) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    LaunchedEffect(viewModel) { viewModel.refresh(byHand = false) }
    LaunchedEffect(viewModel) { viewModel.scratch.collect(onChoose) }
    val c = Fondation.colors
    FondationPage(
        onBack = onBack,
        title = {
            Column {
                PageTitle(stringResource(if (share == null) R.string.choose_project else R.string.start_a_task), size = 18, weight = FontWeight.Bold)
                share?.let { Text(it, style = Type.scaled(12), color = c.muted, maxLines = 1) }
            }
        },
        actions = { RoundBarButton(Sym.Add, stringResource(R.string.add_project), { navigator.open(Route.AddProject) }) },
        bottom = {
            Box(Modifier.padding(start = 28.dp, end = 28.dp, bottom = 4.dp)) { SearchField(state.query, viewModel::onQuery, stringResource(R.string.search_projects)) }
        },
    ) { padding ->
        PullToRefreshBox(state.refreshing, viewModel::refresh, Modifier.fillMaxSize()) {
            Column(
                Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding).padding(horizontal = 20.dp, vertical = 8.dp),
                Arrangement.spacedBy(16.dp),
            ) {
                when {
                    state.loading -> LoadingCard(stringResource(R.string.loading_environments), stringResource(R.string.loading_environments_detail))
                    state.projects.isEmpty() && !state.noMatch -> NoProjectsCard(share == null && state.online, state.starting, { navigator.open(Route.AddProject) }, viewModel::startWithoutProject)
                    else -> {
                        if (share == null) GroupedCard(shape = Shapes.project) {
                            ProjectRow(stringResource(R.string.no_project), stringResource(R.string.no_project_detail), viewModel::startWithoutProject) {
                                Symbol(Sym.ChatsTab, 18, tint = c.muted)
                            }
                        }
                        if (state.noMatch) GroupedCard(shape = Shapes.project) {
                            Column(Modifier.padding(24.dp), Arrangement.spacedBy(6.dp)) {
                                Text(stringResource(R.string.no_matching_projects), style = Type.scaled(18, FontWeight.Bold), color = c.fg)
                                Text(stringResource(R.string.no_matching_projects_detail), style = Type.scaled(14), color = c.muted)
                            }
                        } else GroupedCard(shape = Shapes.project) {
                            state.projects.forEachIndexed { i, p ->
                                if (i > 0) RowSeparator(inset = 0)
                                ProjectRow(p.name, p.rootPath, { onChoose(p.id) }) { ProjectIcon(p.name, 20.dp, projectId = p.id) }
                            }
                        }
                    }
                }
            }
        }
    }
    state.failure?.let { InfoAlert(stringResource(R.string.start_without_project_failed), it, viewModel::failureSeen) }
}

@Composable
private fun NoProjectsCard(canStart: Boolean, starting: Boolean, onAdd: () -> Unit, onStart: () -> Unit) {
    val c = Fondation.colors
    GroupedCard(shape = Shapes.project) {
        Column(Modifier.padding(24.dp), Arrangement.spacedBy(10.dp)) {
            Text(stringResource(R.string.no_projects_found), style = Type.scaled(18, FontWeight.Bold), color = c.fg)
            Text(stringResource(R.string.no_projects_found_detail), style = Type.scaled(14), color = c.muted)
            CapsuleButton(stringResource(R.string.add_new_project), onAdd, size = 15)
            if (canStart) CapsuleButton(stringResource(R.string.start_without_project), onStart, kind = ButtonKind.Secondary, size = 15, busy = starting)
        }
    }
}
