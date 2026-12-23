package app.fondation.android.data

import kotlinx.coroutines.CancellationException
import uniffi.fondation_client_core.ClientException

sealed interface UiError {
    data object Network : UiError
    data object Unauthorized : UiError
    data object Revoked : UiError
    data object Busy : UiError
    data object ThreadClosed : UiError
    data object RootChanged : UiError
    data class Trust(val detail: String) : UiError
    data class PartialCreate(val threadId: String, val runId: String, val idempotencyKey: String) : UiError
    data class Server(val code: Int, val detail: String) : UiError
    data class Other(val detail: String) : UiError
}

/** Text for the user: the core's "not attached" (no machine reached yet) reads as such. */
fun UiError.Other.userText(): String =
    if (detail == "not attached") "Not connected to your computer yet. Try again in a moment." else detail

/** Failure carried by the [Result] of [FondationRepository.call]. */
class UiException(val error: UiError, cause: Throwable? = null) : Exception(error.toString(), cause)

val Throwable.uiError: UiError
    get() = (this as? UiException)?.error ?: toUiError()

fun Throwable.toUiError(): UiError = when (this) {
    is UiException -> error
    is ClientException.Network -> UiError.Network
    is ClientException.Unauthorized -> UiError.Unauthorized
    is ClientException.Revoked -> UiError.Revoked
    is ClientException.ThreadClosed -> UiError.ThreadClosed
    is ClientException.RootChanged -> UiError.RootChanged
    is ClientException.Trust -> UiError.Trust(detail)
    is ClientException.PartialCreate -> UiError.PartialCreate(threadId, runId, idempotencyKey)
    is ClientException.Server ->
        if (code.toInt() == 400 && detail.contains("thread is busy")) UiError.Busy
        else UiError.Server(code.toInt(), detail)
    is ClientException.ProtocolMismatch -> UiError.Other("protocol mismatch (daemon speaks version $got)")
    is ClientException.InvalidState -> UiError.Other(detail)
    is ClientException.Cancelled -> UiError.Other("cancelled")
    else -> UiError.Other(message ?: javaClass.simpleName)
}

internal fun Throwable.rethrowIfCancelled() {
    if (this is CancellationException) throw this
}
