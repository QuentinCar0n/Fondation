package app.fondation.android.data

import uniffi.fondation_client_core.QueryItem
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.RequestOptions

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
    suspend fun put(path: String, json: String): Result<DaemonAnswer> = throw NotImplementedError("PUT $path")
    suspend fun patch(path: String, json: String): Result<DaemonAnswer> = throw NotImplementedError("PATCH $path")
}

/** The generic call of the core, on the machine the app is attached to. */
class CoreDaemonApi(private val repo: FondationRepository) : DaemonApi {
    override suspend fun get(path: String, query: Map<String, String>) = ask(RequestMethod.GET, path, query, null)
    override suspend fun post(path: String, json: String) = ask(RequestMethod.POST, path, emptyMap(), json)
    override suspend fun put(path: String, json: String) = ask(RequestMethod.PUT, path, emptyMap(), json)
    override suspend fun patch(path: String, json: String) = ask(RequestMethod.PATCH, path, emptyMap(), json)

    private suspend fun ask(method: RequestMethod, path: String, query: Map<String, String>, body: String?): Result<DaemonAnswer> = repo.call {
        val answer = request(method, path, query.map { (k, v) -> QueryItem(k, v) }, body, RequestOptions(anyStatus = true))
        DaemonAnswer(answer.status.toInt(), answer.bodyJson ?: answer.bodyText.orEmpty())
    }
}
