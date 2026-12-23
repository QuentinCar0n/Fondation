package app.fondation.android.ui.thread.status

import app.fondation.android.R
import app.fondation.android.data.ThreadRemote
import app.fondation.android.ui.thread.ThreadAlert
import app.fondation.android.ui.thread.UiText
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

data class StopState(
    /** Stop was asked and the agent has not answered yet. */
    val pending: Boolean = false,
    /** Past [StopWatch.PATIENCE_MS]: "Not responding to Stop". */
    val unresponsive: Boolean = false,
    /** The process of the agent still runs. */
    val alive: Boolean = false,
    val forcing: Boolean = false,
)

/** What follows a tap on Stop: the pill, then "Force stop" when the agent does not answer. */
class StopWatch(
    private val threadId: String, private val remote: ThreadRemote, private val scope: CoroutineScope, private val alert: (ThreadAlert) -> Unit,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val _state = MutableStateFlow(StopState())
    val state: StateFlow<StopState> = _state.asStateFlow()
    private var watch: Job? = null

    fun asked() {
        watch?.cancel()
        _state.value = StopState(pending = true, alive = true)
        val since = now()
        watch = scope.launch {
            while (true) {
                if (remote.agentAlive(threadId) == false) { _state.value = StopState(); return@launch }
                delay(1_000)
                if (now() - since > PATIENCE_MS) _state.value = _state.value.copy(unresponsive = true)
            }
        }
    }

    fun force() {
        if (_state.value.forcing) return
        _state.value = _state.value.copy(forcing = true)
        scope.launch {
            val result = remote.forceStop(threadId)
            watch?.cancel()
            _state.value = StopState()
            when {
                result == null -> alert(ThreadAlert(UiText.of(R.string.force_stop_failed)))
                result.outcome == "releasing" -> alert(ThreadAlert(UiText.of(R.string.force_stop_releasing)))
                result.outcome == "shared" -> alert(
                    ThreadAlert(
                        UiText.of(R.string.force_stop_shared),
                        when (result.sharedWith) {
                            0 -> UiText.of(R.string.force_stop_shared_others)
                            1 -> UiText.of(R.string.force_stop_shared_one)
                            else -> UiText.of(R.string.force_stop_shared_many, result.sharedWith)
                        },
                    ),
                )
            }
        }
    }

    companion object { const val PATIENCE_MS = 8_000L }
}
