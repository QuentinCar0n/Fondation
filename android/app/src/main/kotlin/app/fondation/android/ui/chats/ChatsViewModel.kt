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
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.ThreadView

data class ProjectGroup(val project: ProjectView, val threads: List<ThreadView>)

data class ChatsState(val groups: List<ProjectGroup> = emptyList(), val refreshing: Boolean = false)

enum class ThreadBadge { RUNNING, WAITING, NONE }

fun badgeFor(status: String): ThreadBadge = when (status) {
    "running", "starting", "compacting" -> ThreadBadge.RUNNING
    "awaiting_input", "awaiting_checkpoint" -> ThreadBadge.WAITING
    else -> ThreadBadge.NONE
}

class ChatsViewModel(private val repo: FondationRepository) : ViewModel() {
    private val refreshing = MutableStateFlow(false)

    val state: StateFlow<ChatsState> = combine(repo.shell, refreshing) { shell, busy ->
        val byProject = shell?.activeThreads.orEmpty().groupBy { it.projectId }
        val groups = shell?.projects.orEmpty().mapNotNull { p ->
            byProject[p.id]?.let { ProjectGroup(p, it.sortedByDescending { t -> t.updatedAtMs }) }
        }
        ChatsState(groups, busy)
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
