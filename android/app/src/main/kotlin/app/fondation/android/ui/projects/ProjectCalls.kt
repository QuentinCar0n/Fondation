package app.fondation.android.ui.projects

import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.DaemonApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.CloneTarget
import uniffi.fondation_client_core.ConnectionRights
import uniffi.fondation_client_core.connectionRights
import uniffi.fondation_client_core.connectionScopesPlan
import uniffi.fondation_client_core.githubCloneTarget
import uniffi.fondation_client_core.githubRepositoryOfRemote

/** The GitHub app of the machine is not installed on the owner of a repository. */
data class AppAccessSuggestion(val app: String, val owner: String, val repository: String, val installUrl: String)

@Serializable data class Folder(val name: String, val path: String)
@Serializable data class FolderListing(val path: String, val parent: String? = null, val home: String = "", val exists: Boolean = false, val entries: List<Folder> = emptyList())

/** An id, or why there is none. */
sealed interface Added {
    data class Project(val id: String) : Added
    data class Refused(val text: String) : Added
}

/** Folders and repositories of the machine, for the add project assistant. */
class ProjectCalls(private val api: DaemonApi) {
    private val json = Json { ignoreUnknownKeys = true }

    /** Unknown rights allow everything: the machine then refuses what it does not. */
    suspend fun rights(): ConnectionRights {
        val answer = api.get(connectionScopesPlan().path).getOrNull()
        return connectionRights(answer?.status?.toUShort(), answer?.body.orEmpty(), null)
    }

    suspend fun githubAvailable(): Boolean = api.get("/api/sources/github-repos", mapOf("limit" to "1")).getOrNull()?.status == 200

    /** The home folder without a [path]. The machine reads `~`. */
    suspend fun browse(path: String?): FolderListing? =
        api.get("/api/sources/browse", if (path.isNullOrEmpty()) emptyMap() else mapOf("path" to path)).getOrNull()?.takeIf { it.status == 200 }
            ?.let { runCatching { json.decodeFromString<FolderListing>(it.body) }.getOrNull() }

    suspend fun create(parent: String, name: String) = add("/api/sources/new-project") { put("parent", parent); put("name", name) }
    suspend fun addFolder(path: String) = add("/api/sources/local") { put("path", path) }

    /** [background]: the project comes at once and the draft shows the clone. */
    suspend fun clone(target: CloneTarget, parent: String, background: Boolean) =
        add(if (background) "/api/sources/clone-background" else "/api/sources/clone", "Could not start the clone.") { put("url", target.url); put("parent", parent); put("name", target.name) }

    private suspend fun add(path: String, otherwise: String = "Request failed.", body: JsonObjectBuilder.() -> Unit): Added {
        val a = api.postSlow(path, buildJsonObject(body).toString(), SLOW_MS).getOrNull() ?: return Added.Refused("Could not reach the environment.")
        val id = a.takeIf { it.status == 200 }?.let { field(it, "project_id") }
        return id?.let(Added::Project) ?: Added.Refused(if (a.ok) otherwise else a.body.trim().ifEmpty { otherwise })
    }

    /** Null when the private repository was made. */
    suspend fun publish(projectId: String, name: String): String? = refusal(
        api.postSlow("/api/projects/$projectId/git/publish", buildJsonObject { put("provider", "github"); put("name", name); put("public", false); put("repository", "") }.toString(), 120_000).getOrNull(),
        "The environment did not answer.",
    ) { "HTTP ${it.status}" }

    suspend fun moveThread(threadId: String, projectId: String): String? =
        refusal(api.postSlow("/api/shell/threads/$threadId/move", buildJsonObject { put("project_id", projectId) }.toString(), 20_000).getOrNull(), "Could not move the thread.") { "Could not move the thread." }

    suspend fun setFolder(threadId: String, changeProject: Boolean, path: String): String? = refusal(
        api.post("/api/threads/$threadId/workspace-folder", buildJsonObject { put("mode", if (changeProject) "project-directory" else "directory"); put("path", path) }.toString()).getOrNull(),
        "Could not reach the environment.",
    ) { "Could not change the workspace." }

    private fun refusal(a: DaemonAnswer?, silent: String, otherwise: (DaemonAnswer) -> String): String? = when {
        a == null -> silent
        a.ok -> null
        else -> a.body.trim().ifEmpty { otherwise(a) }
    }

    /** The machine checks the repository (`gh repo view`). */
    suspend fun lookup(repository: String): Result<CloneTarget> {
        val a = api.get("/api/sources/github-repo", mapOf("repo" to repository)).getOrNull() ?: return Result.failure(Exception("Could not reach the environment."))
        val name = a.takeIf { it.status == 200 }?.let { field(it, "name_with_owner") }
            ?: return Result.failure(Exception(a.body.trim().takeIf { it.isNotEmpty() && !a.ok } ?: "Could not look up $repository."))
        return Result.success(githubCloneTarget(name, field(a, "url").orEmpty()))
    }

    suspend fun appAccess(remote: String): AppAccessSuggestion? {
        val repository = githubRepositoryOfRemote(remote) ?: return null
        val status = api.get("/api/github-app").getOrNull()?.takeIf { it.status == 200 }?.let(::obj) ?: return null
        if (status.flag("signed_in", "signedIn") != true) return null
        val install = status.word("install_url", "installUrl") ?: return null
        val reach = api.get("/api/github-app/reach", mapOf("repository" to repository)).getOrNull()?.takeIf { it.status == 200 }?.let(::obj)
        if (reach?.word("reach") != "not-covered") return null
        return AppAccessSuggestion(status.word("app_name", "appName") ?: "Fondation", repository.substringBefore('/'), repository, install)
    }

    private fun obj(a: DaemonAnswer): JsonObject? = runCatching { Json.parseToJsonElement(a.body) as? JsonObject }.getOrNull()
    private fun field(a: DaemonAnswer, key: String): String? = obj(a)?.word(key)
    private fun JsonObject.word(vararg keys: String) = keys.firstNotNullOfOrNull { k -> runCatching { get(k)?.jsonPrimitive?.contentOrNull }.getOrNull() }
    private fun JsonObject.flag(vararg keys: String) = keys.firstNotNullOfOrNull { k -> runCatching { get(k)?.jsonPrimitive?.booleanOrNull }.getOrNull() }

    private companion object { const val SLOW_MS = 620_000L }
}

/** `parent/name`, with one slash. */
internal fun joined(parent: String, name: String): String = parent.trimEnd('/') + "/" + name.trim()
