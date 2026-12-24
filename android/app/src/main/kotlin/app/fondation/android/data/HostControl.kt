package app.fondation.android.data

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.HostAppStatus
import uniffi.fondation_client_core.HostLaunchStep
import uniffi.fondation_client_core.HostRelaunch
import uniffi.fondation_client_core.RelaunchTarget
import uniffi.fondation_client_core.RelaunchView

/** The start of the app of a machine of the account. */
data class HostLaunch(val hostId: String, val name: String, val step: HostLaunchStep, val seconds: Int = 0) {
    val running: Boolean get() = step is HostLaunchStep.Reaching || step is HostLaunchStep.Opening || step is HostLaunchStep.WaitingForApp
}

data class HostControlState(val status: HostAppStatus? = null, val relaunch: RelaunchView? = null, val launch: HostLaunch? = null) {
    val running: Boolean get() = relaunch?.running == true
    val appClosed: Boolean get() = status?.appRunning == false
}

/** The app and the service of the machine in use. One for the whole app: a restart goes on when its page is left. */
class HostControl(private val repo: FondationRepository, private val daemon: DaemonApi, private val scope: CoroutineScope) {
    private val core by lazy { HostRelaunch() }
    private val _state = MutableStateFlow(HostControlState())
    val state: StateFlow<HostControlState> = _state.asStateFlow()
    private var job: Job? = null

    suspend fun refresh() {
        if (_state.value.running) return
        val a = daemon.run(core.statusPlan()).getOrNull()
        core.statusRead((a?.status ?: 0).toUShort(), a?.body.orEmpty(), clock())
        _state.update { it.copy(status = core.hostStatus()) }
    }

    fun relaunch(target: RelaunchTarget) {
        if (_state.value.running) return
        job = scope.launch {
            val plan = core.start(target)
            // "Asking Studio..." shows before the machine answers.
            show(core.statusRead(0u, "", clock()))
            val asked = daemon.run(plan).getOrNull()
            var view = core.requested((asked?.status ?: 0).toUShort(), asked?.body.orEmpty(), clock())
            show(view)
            while (view.running) {
                delay(view.pollAfterMs?.toLong() ?: break)
                val a = daemon.run(core.statusPlan()).getOrNull()
                view = core.statusRead((a?.status ?: 0).toUShort(), a?.body.orEmpty(), clock())
                show(view)
                if (view.reconnect) repo.retryNow()
            }
        }
    }

    private fun show(view: RelaunchView) = _state.update { it.copy(relaunch = view, status = core.hostStatus() ?: it.status) }

    fun relaunchSeen() { core.reset(); _state.update { it.copy(relaunch = null) } }

    /** Connects to a machine of the account and opens its app. */
    fun launch(hostId: String, name: String) {
        if (_state.value.launch?.running == true) return
        job = scope.launch {
            _state.update { it.copy(launch = HostLaunch(hostId, name, HostLaunchStep.Reaching)) }
            if (repo.chosen.value != FondationRepository.CONNECT_PREFIX + hostId) repo.use(FondationRepository.CONNECT_PREFIX + hostId) else repo.retryNow()
            val last = repo.call { launchHostApp { step, s -> _state.update { it.copy(launch = HostLaunch(hostId, name, step, s)) } } }.getOrDefault(HostLaunchStep.Unreachable)
            _state.update { it.copy(launch = HostLaunch(hostId, name, last)) }
            refresh()
        }
    }

    fun launchSeen() = _state.update { it.copy(launch = null) }

    private fun clock() = System.nanoTime() / 1_000_000
}
