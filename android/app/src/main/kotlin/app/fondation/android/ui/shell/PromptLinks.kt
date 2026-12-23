package app.fondation.android.ui.shell

import app.fondation.android.data.DaemonApi
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import uniffi.fondation_client_core.AppLink
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.remoteIsRepository

/** Finds what a prompt link names on the machine. It only reads: the user sends the prompt. */
class PromptLinks(private val api: DaemonApi) {
    /** The project whose origin is the repository. Null: none, or the machine did not answer. */
    suspend fun project(repository: String, projects: List<ProjectView>): String? = projects.firstOrNull { p ->
        // A query that matches no repository: only the remote of the project is wanted.
        val answer = api.get("/api/projects/${p.id}/clone-source", mapOf("query" to "\u0001")).getOrNull()?.takeIf { it.ok }
        val remote = answer?.let { runCatching { Json.parseToJsonElement(it.body).jsonObject["remote_url"]?.jsonPrimitive?.contentOrNull }.getOrNull() }
        remote != null && remoteIsRepository(remote, repository)
    }?.id

    /** What is said above the composer about the draft. */
    suspend fun notice(link: AppLink.Prompt, projectId: String?): String {
        val number = link.pullRequest
        val missing = number != null && projectId != null && api.get("/api/mobile/projects/$projectId/prs/$number").getOrNull()?.ok != true
        return if (missing) "$NOTICE\n\nPull request #$number could not be loaded, so this task starts from your default branch." else NOTICE
    }

    companion object { const val NOTICE = "This prompt came from a link. Read it before you send." }
}
