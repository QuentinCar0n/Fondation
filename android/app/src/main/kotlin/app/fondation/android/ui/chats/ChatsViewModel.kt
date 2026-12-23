package app.fondation.android.ui.chats

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ProjectSortKey
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.ThreadSortKey
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.orderProjectsByActivity

data class ProjectGroup(val project: ProjectView, val threads: List<ThreadView>)

data class ChatsState(
    val groups: List<ProjectGroup> = emptyList(),
    val refreshing: Boolean = false,
    /** The projects of the user, the one used last first. */
    val recentProjects: List<ProjectView> = emptyList(),
)

enum class ThreadBadge { RUNNING, WAITING, NONE }

fun badgeFor(status: String): ThreadBadge = when (status) {
    "running", "starting", "compacting" -> ThreadBadge.RUNNING
    "awaiting_input", "awaiting_checkpoint" -> ThreadBadge.WAITING
    else -> ThreadBadge.NONE
}

class ChatsViewModel(private val repo: FondationRepository) : ViewModel() {
    private val refreshing = MutableStateFlow(false)

    val state: StateFlow<ChatsState> = combine(repo.shell, refreshing) { shell, busy ->
        val byProject = shell?.activeThreads.orEmpty().filter { !it.isSideChat }.groupBy { it.projectId }
        val groups = shell?.projects.orEmpty().mapNotNull { p ->
            byProject[p.id]?.let { ProjectGroup(p, it.sortedByDescending { t -> t.updatedAtMs }) }
        }
        val order = orderProjectsByActivity(
            shell?.projects.orEmpty().map { ProjectSortKey(it.id, it.name, 0) },
            shell?.activeThreads.orEmpty().mapNotNull { t -> t.projectId?.let { ThreadSortKey(t.id, it, t.updatedAtMs, null, null) } },
        )
        ChatsState(groups, busy, order.mapNotNull { id -> shell?.projects?.firstOrNull { it.id == id } })
    }.stateIn(viewModelScope, SharingStarted.Eagerly, ChatsState())

    fun refresh() {
        if (refreshing.value) return
        refreshing.value = true
        viewModelScope.launch {
            try {
                repo.call { refreshShell() }
            } finally {
                refreshing.value = false
            }
        }
    }
}
