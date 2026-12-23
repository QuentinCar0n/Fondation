package app.fondation.android.data

/** Answer of a daemon route: the status, and the body when it is text or JSON. */
data class DaemonAnswer(val status: Int, val body: String) {
    val ok: Boolean get() = status in 200..299
}

/**
 * Any route of the daemon, for the calls the typed client does not have. The errors are those of
 * [FondationRepository.call]. A status outside 2xx is an answer, not a failure.
 */
interface DaemonApi {
    suspend fun get(path: String, query: Map<String, String> = emptyMap()): Result<DaemonAnswer>
    suspend fun post(path: String, json: String = "{}"): Result<DaemonAnswer>
}

/** Until the generic call of the core is in the bindings: every call says that it cannot be made. */
object NoDaemonApi : DaemonApi {
    private fun <T> refuse(): Result<T> = Result.failure(UiException(UiError.Other("This version of the app cannot ask the machine for this yet.")))
    override suspend fun get(path: String, query: Map<String, String>): Result<DaemonAnswer> = refuse()
    override suspend fun post(path: String, json: String): Result<DaemonAnswer> = refuse()
}
