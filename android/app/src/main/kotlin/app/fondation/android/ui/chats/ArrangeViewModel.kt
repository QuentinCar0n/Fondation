package app.fondation.android.ui.chats

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ArrangeMove
import uniffi.fondation_client_core.ArrangeSection
import uniffi.fondation_client_core.ArrangeSections
import uniffi.fondation_client_core.ArrangeStep
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.arrangeMove
import uniffi.fondation_client_core.arrangeSections
import uniffi.fondation_client_core.threadList

data class ArrangeState(
    val sections: ArrangeSections? = null,
    val snoozedOpen: Boolean = false,
    val settledOpen: Boolean = false,
    val settledShown: Int = SETTLED_FIRST,
    val loading: Boolean = false,
    val loadFailed: Boolean = false,
    /** A move is on its way: the handles wait. */
    val busy: Boolean = false,
    val refused: Boolean = false,
) {
    val settledHidden: Int get() = ((sections?.settledCount?.toInt() ?: 0) - settledShown).coerceAtLeast(0)
}

/** "Arrange threads": the threads by section, and the moves between them. */
class ArrangeViewModel(private val repo: FondationRepository, private val api: DaemonApi, private val now: () -> Long = System::currentTimeMillis) : ViewModel() {
    private val actions = ChatActions(api)
    private val local = MutableStateFlow(ArrangeState())
    private val settled = MutableStateFlow(emptyList<ThreadView>())

    val state: StateFlow<ArrangeState> = combine(repo.shell, settled, local) { shell, known, l ->
        if (shell == null) l else l.copy(sections = arrangeSections(shell.activeThreads, known, shell.settledCount, now()))
    }.stateIn(viewModelScope, SharingStarted.Eagerly, ArrangeState())

    init { viewModelScope.launch { load(0) } }

    /** What dropping [id] there does. Null: nothing. */
    fun plan(id: String, from: ArrangeSection, to: ArrangeSection, before: String?): ArrangeMove? =
        arrangeMove(id, from, to, before, state.value.sections?.pinned.orEmpty().map { it.id })

    /** One place up or down in Pinned. */
    fun step(id: String, up: Boolean): ArrangeMove? {
        val order = state.value.sections?.pinned.orEmpty().map { it.id }
        val at = order.indexOf(id)
        if (at < 0 || (up && at == 0) || (!up && at == order.lastIndex)) return null
        return plan(id, ArrangeSection.PINNED, ArrangeSection.PINNED, if (up) order[at - 1] else order.getOrNull(at + 2))
    }

    fun apply(id: String, move: ArrangeMove) {
        if (local.value.busy) return
        local.update { it.copy(busy = true) }
        viewModelScope.launch {
            val one = listOf(id)
            // The first refusal stops the move: the next steps suppose it.
            val refused = move.steps.any { s ->
                when (s) {
                    ArrangeStep.Settle -> actions.settle(one, true).isNotEmpty()
                    ArrangeStep.Unsettle -> actions.settle(one, false).isNotEmpty()
                    ArrangeStep.Wake -> actions.snooze(mapOf(id to null)).isNotEmpty()
                    ArrangeStep.Pin -> actions.pin(one, true).isNotEmpty()
                    ArrangeStep.Unpin -> actions.pin(one, false).isNotEmpty()
                    is ArrangeStep.Order -> actions.reorderPinned(s.ids) != null
                }
            }
            repo.call { refreshShell() }
            if (move.steps.any { it == ArrangeStep.Settle || it == ArrangeStep.Unsettle }) { settled.value = emptyList(); load(0) }
            local.update { it.copy(busy = false, refused = refused) }
        }
    }

    fun refusalSeen() = local.update { it.copy(refused = false) }
    fun toggleSnoozed() = local.update { it.copy(snoozedOpen = !it.snoozedOpen) }
    fun toggleSettled() { local.update { it.copy(settledOpen = !it.settledOpen) }; fill() }

    fun showMore() {
        if (local.value.loading) return
        if (!local.value.loadFailed) local.update { it.copy(settledShown = it.settledShown + PAGE) }
        fill()
    }

    /** Reads the pages the shown rows need. */
    private fun fill() {
        val s = state.value
        val want = minOf(local.value.settledShown, s.sections?.settledCount?.toInt() ?: 0)
        if (settled.value.size < want) viewModelScope.launch { load(settled.value.size) }
    }

    private suspend fun load(offset: Int) {
        if (local.value.loading) return
        local.update { it.copy(loading = true, loadFailed = false) }
        val page = api.get("/api/shell/archived", mapOf("offset" to "$offset", "limit" to "$PAGE")).getOrNull()?.takeIf { it.ok }
        page?.let { a -> settled.update { it + threadList(a.body) } }
        local.update { it.copy(loading = false, loadFailed = page == null) }
    }

    private companion object { const val PAGE = 25 }
}
