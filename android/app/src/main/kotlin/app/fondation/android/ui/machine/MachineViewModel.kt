package app.fondation.android.ui.machine

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import app.fondation.android.data.uiError
import app.fondation.android.ui.shell.Route
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.mapLatest
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState

data class MachineState(
    val machineName: String? = null,
    val connection: ConnectionState = ConnectionState.OFFLINE,
    val signedIn: Boolean = false,
    val error: UiError? = null,
)

@OptIn(ExperimentalCoroutinesApi::class)
class MachineViewModel(private val repo: FondationRepository) : ViewModel() {
    private val error = MutableStateFlow<UiError?>(null)
    private val accountTick = MutableStateFlow(0)

    // Kept apart from the state so a new signed-in value is re-read after a sign-out or a new attach.
    private val signedIn: Flow<Boolean> = combine(repo.connection, accountTick) { _, _ -> }
        .mapLatest { repo.isSignedIn() }
        .flowOn(Dispatchers.IO)

    val state: StateFlow<MachineState> = combine(repo.shell, repo.connection, signedIn, error) { shell, c, s, e ->
        MachineState(shell?.environmentName, c, s, e)
    }.stateIn(viewModelScope, SharingStarted.Eagerly, MachineState())

    private val _navigate = Channel<Route>(Channel.BUFFERED)
    val navigate: Flow<Route> = _navigate.receiveAsFlow()

    /** Signs the account out in the core, then goes back to pairing. */
    fun signOut() {
        error.value = null
        viewModelScope.launch {
            repo.call { accountSignOut() }
                .onSuccess {
                    repo.forgetAccount()
                    accountTick.value++
                    _navigate.send(Route.Pairing())
                }
                .onFailure { error.value = it.uiError }
        }
    }
}
