package app.fondation.android.ui.pairing

import android.os.Build
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import app.fondation.android.data.uiError
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.MachineView
import uniffi.fondation_client_core.PairOutcome

sealed interface PairingState {
    data object Idle : PairingState
    data object Working : PairingState
    data class WaitingApproval(val verificationCode: String) : PairingState
    data class EmailCodeSent(val email: String) : PairingState
    /** Signed in, but an approved device of the account must approve this one first. */
    data class WaitingDeviceApproval(val approvalCode: String?) : PairingState
    data class ChooseMachine(val machines: List<MachineView>, val error: UiError? = null) : PairingState
    data object Done : PairingState
    data class Failed(val error: UiError) : PairingState
}

/** Local pairing (`fondation://pair` link or QR) and Fondation Connect sign-in. */
class PairingViewModel(
    private val repo: FondationRepository,
    private val accountUrl: String,
    private val deviceName: String? = Build.MODEL,
) : ViewModel() {
    private val _state = MutableStateFlow<PairingState>(PairingState.Idle)
    val state: StateFlow<PairingState> = _state.asStateFlow()

    private var job: Job? = null
    private var email: String? = null

    /** A link from the QR scanner. Values that are not pairing links are ignored. */
    fun onLink(link: String) {
        val trimmed = link.trim()
        if (!isPairLink(trimmed) || !canStartPairing()) return
        launchWork {
            handle(repo.call { pair(trimmed) })
        }
    }

    /** A link pasted by hand (the iPhone app has no shorter hand-typed code either). */
    fun onCode(code: String) {
        val trimmed = code.trim()
        if (!canStartPairing()) return
        if (isPairLink(trimmed)) onLink(trimmed)
        else _state.value = PairingState.Failed(UiError.Other("This is not a Fondation pairing link"))
    }

    /** An address and the code the machine shows. */
    fun onAddress(address: String, code: String) {
        if (!canStartPairing()) return
        launchWork { handle(repo.call { pairWithCode(address, code) }) }
    }

    /** Leaves a finished or failed try behind. */
    fun reset() { job?.cancel(); _state.value = PairingState.Idle }

    fun onEmail(email: String) {
        val mail = email.trim()
        this.email = mail
        launchWork {
            repo.call { accountRequestCode(accountUrl, mail) }
                .onSuccess { _state.value = PairingState.EmailCodeSent(mail) }
                .onFailure { _state.value = PairingState.Failed(it.uiError) }
        }
    }

    fun onEmailCode(code: String) {
        val mail = email ?: return
        launchWork {
            val signedIn = repo.call { accountSignInWithCode(accountUrl, mail, code.trim(), deviceName) }
            if (signedIn.isFailure) return@launchWork fail(signedIn.exceptionOrNull()!!)
            loadMachines()
        }
    }

    /** "I approved it": checks again now while waiting for the approval of this device. */
    fun onCheckApproval() {
        if (_state.value !is PairingState.WaitingDeviceApproval) return
        launchWork { loadMachines() }
    }

    /**
     * Lists the account's machines. A device that is not approved yet is refused (403): wait for
     * the approval from another device, polling like local pairing does.
     */
    private suspend fun loadMachines() {
        var polls = 0
        while (true) {
            val listed = repo.call { accountMachines() }
            listed.onSuccess { _state.value = PairingState.ChooseMachine(it) }
            val failure = listed.exceptionOrNull() ?: return
            val pending = repo.call { accountDevicePending() }.getOrDefault(false)
            if (!pending) return fail(failure)
            _state.value = PairingState.WaitingDeviceApproval(repo.call { accountApprovalCode() }.getOrNull())
            if (polls >= MAX_POLLS) {
                _state.value = PairingState.Failed(UiError.Other(APPROVAL_TIMEOUT))
                return
            }
            delay(POLL_INTERVAL_MS)
            polls++
        }
    }

    fun onMachine(machineId: String) {
        val machines = (_state.value as? PairingState.ChooseMachine)?.machines
        launchWork {
            val attached = repo.call { attachViaConnect(machineId) }
            if (attached.isFailure) {
                val error = attached.exceptionOrNull()!!.uiError
                _state.value = if (machines != null) PairingState.ChooseMachine(machines, error) else PairingState.Failed(error)
                return@launchWork
            }
            repo.rememberConnectMachine(machineId)
            finish()
        }
    }

    private fun canStartPairing(): Boolean {
        val s = _state.value
        return job?.isActive != true && s !is PairingState.Working &&
            s !is PairingState.WaitingApproval && s !is PairingState.WaitingDeviceApproval && s !is PairingState.Done
    }

    private fun launchWork(block: suspend () -> Unit) {
        job?.cancel()
        _state.value = PairingState.Working
        job = viewModelScope.launch { block() }
    }

    private fun fail(t: Throwable) { _state.value = PairingState.Failed(t.uiError) }

    private suspend fun handle(result: Result<PairOutcome>) {
        var outcome = result.getOrElse { return fail(it) }
        var polls = 0
        while (true) {
            when (val o = outcome) {
                is PairOutcome.Paired -> {
                    repo.rememberPairedMachine()
                    return finish()
                }
                is PairOutcome.PendingApproval -> {
                    _state.value = PairingState.WaitingApproval(o.verificationCode)
                    if (polls >= MAX_POLLS) {
                        _state.value = PairingState.Failed(UiError.Other("timeout"))
                        return
                    }
                    delay(POLL_INTERVAL_MS)
                    polls++
                    outcome = repo.call { resumePairing(o.requestId) }.getOrElse { return fail(it) }
                }
            }
        }
    }

    private suspend fun finish() {
        repo.call { start() }
            .onSuccess { _state.value = PairingState.Done }
            .onFailure { fail(it) }
    }

    companion object {
        const val PAIR_PREFIX = "fondation://pair?"
        const val POLL_INTERVAL_MS = 2_000L
        const val MAX_POLLS = 60
        const val APPROVAL_TIMEOUT = "This device was not approved in time. Approve it on another device, then sign in again."
    }
}

/** Shared by the scanner and the ViewModel: is this value a Fondation pairing link? */
fun isPairLink(value: String): Boolean = value.trim().startsWith(PairingViewModel.PAIR_PREFIX)
