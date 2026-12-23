package app.fondation.android.ui.shell

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.components.ToastCenter
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import uniffi.fondation_client_core.navigationSections
import uniffi.fondation_client_core.newChatProject
import uniffi.fondation_client_core.recentThreads

/**
 * Holds the shell for as long as the activity's task: across a rotation as it is, and across the
 * end of the process in the saved state.
 */
class ShellViewModel(
    private val repo: FondationRepository,
    private val settings: SettingsStore,
    share: ShareInbox,
    private val saved: SavedStateHandle,
    private val onRecentThreads: (List<Pair<String, String>>) -> Unit = {},
    private val launch: LaunchRoutes = LaunchRoutes(settings),
) : ViewModel() {
    val toasts = ToastCenter()

    val shell: ShellModel

    init {
        launch.begin()
        val restored = saved.get<String>(KEY)?.let { runCatching { json.decodeFromString<ShellState>(it) }.getOrNull() }
        val (path, project) = launch.opening()
        shell = ShellModel(
            restored ?: ShellState(chats = path, homeProject = project, auto = path.takeIf { it.isNotEmpty() }),
            sections = { navigationSections(settings.text(SettingKeys.HIDDEN_TABS)) },
            newChatProject = { newChatProject(settings.state) },
            shareWaits = { share.current.value != null },
            selectReview = { settings.set(SettingKeys.REVIEW_SECTION, if (it) "issues" else "prs") },
        )
        viewModelScope.launch {
            shell.state.collect { state -> saved[KEY] = json.encodeToString(state.copy(palette = false, focusHome = false, insert = null)) }
        }
        viewModelScope.launch {
            // The project of a thread is known once the machine or the cache names it.
            combine(shell.state, repo.shell) { state, threads -> state to threads }
                .distinctUntilChanged { a, b -> a.first.chats == b.first.chats && a.first.homeProject == b.first.homeProject && (a.second == null) == (b.second == null) }
                .collect { (state, threads) -> launch.record(state, threads) }
        }
        viewModelScope.launch {
            combine(repo.shell, settings.revision) { threads, _ ->
                recentThreads(settings.state).mapNotNull { id -> threads?.activeThreads?.firstOrNull { it.id == id } }.map { it.id to it.title }
            }.distinctUntilChanged().collect(onRecentThreads)
        }
    }

    fun toBackground() = launch.toBackground(shell.state.value)

    fun toForeground() {
        if (!launch.toForeground(shell.state.value, repo.shell.value)) return
        val (path, project) = launch.opening()
        shell.opening(path, project)
    }

    private companion object {
        const val KEY = "shell"
        val json = Json { ignoreUnknownKeys = true }
    }
}
