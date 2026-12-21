package app.fondation.android.ui.home

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import app.fondation.android.data.uiError
import java.util.UUID
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SendOptions

data class HomeState(
    val projects: List<ProjectView> = emptyList(),
    val selectedProjectId: String? = null,
    val draft: String = "",
    val sending: Boolean = false,
    val error: UiError? = null,
)

/**
 * Provider instance used for new conversations. `ShellView` does not expose the daemon's default
 * instance, so this is the protocol default (`default_provider` in fondation-protocol).
 */
internal const val DEFAULT_PROVIDER_INSTANCE_ID = "claude-default"

class HomeViewModel(private val repo: FondationRepository) : ViewModel() {
    private data class Local(
        val selected: String? = null,
        val draft: String = "",
        val sending: Boolean = false,
        val error: UiError? = null,
    )

    private val local = MutableStateFlow(Local())

    // Kept while the draft is unchanged, so a retry or a double tap is one message on the daemon.
    private var idempotencyKey: String? = null

    // Buffered channel: an id emitted while nothing collects (screen stopped) is delivered later.
    private val _openThread = Channel<String>(Channel.BUFFERED)
    val openThread: Flow<String> = _openThread.receiveAsFlow()

    val connection: StateFlow<ConnectionState> = repo.connection

    val state: StateFlow<HomeState> = combine(repo.shell, local) { shell, l -> homeState(shell?.projects.orEmpty(), l) }
        .stateIn(viewModelScope, SharingStarted.Eagerly, HomeState())

    private fun homeState(projects: List<ProjectView>, l: Local): HomeState {
        val selected = l.selected?.takeIf { id -> projects.any { it.id == id } } ?: projects.firstOrNull()?.id
        return HomeState(projects, selected, l.draft, l.sending, l.error)
    }

    fun onDraft(text: String) {
        if (text != local.value.draft) idempotencyKey = null
        local.value = local.value.copy(draft = text, error = null)
    }

    fun onProject(id: String) {
        if (id != homeState(repo.shell.value?.projects.orEmpty(), local.value).selectedProjectId) idempotencyKey = null
        local.value = local.value.copy(selected = id, error = null)
    }

    fun send() {
        // Read the sources, not [state]: it may not have caught up with an edit made just before.
        val s = homeState(repo.shell.value?.projects.orEmpty(), local.value)
        val sentDraft = s.draft
        val text = sentDraft.trim()
        val project = s.selectedProjectId
        if (text.isEmpty() || project == null || s.sending) return
        val key = idempotencyKey ?: UUID.randomUUID().toString().also { idempotencyKey = it }
        local.value = local.value.copy(sending = true, error = null)
        viewModelScope.launch {
            val result = repo.call {
                createThread(project, DEFAULT_PROVIDER_INSTANCE_ID, text, null, SendOptions(idempotencyKey = key))
            }
            val created = result.getOrNull()?.threadId
            val partial = result.exceptionOrNull()?.uiError as? UiError.PartialCreate
            val opened = created ?: partial?.threadId
            if (opened != null) {
                idempotencyKey = null
                // Keep text typed while the request was in flight.
                val draft = local.value.draft.takeIf { it != sentDraft }.orEmpty()
                local.value = local.value.copy(draft = draft, sending = false, error = null)
                _openThread.send(opened)
            } else {
                local.value = local.value.copy(sending = false, error = result.exceptionOrNull()?.uiError)
            }
        }
    }
}
