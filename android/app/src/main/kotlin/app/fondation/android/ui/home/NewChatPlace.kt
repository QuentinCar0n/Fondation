package app.fondation.android.ui.home

import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import java.util.UUID
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import uniffi.fondation_client_core.CallPlan
import uniffi.fondation_client_core.CloneBanner
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.DraftBranch
import uniffi.fondation_client_core.DraftBranches
import uniffi.fondation_client_core.DraftCheckout
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.RepositorySelection
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.WorktreeRepository
import uniffi.fondation_client_core.cloneBanner
import uniffi.fondation_client_core.draftBranches
import uniffi.fondation_client_core.draftCheckout
import uniffi.fondation_client_core.draftPickBranch
import uniffi.fondation_client_core.draftSwitchFailure
import uniffi.fondation_client_core.draftSwitchPlan
import uniffi.fondation_client_core.repositorySelection
import uniffi.fondation_client_core.worktreeRepositories
import uniffi.fondation_client_core.worktreeRepositoriesPlan

/** Where a new chat starts: its project, its branch, its repositories. */
data class PlaceState(
    val project: ProjectView? = null,
    val draft: DraftBranch = DraftBranch(worktree = false, branch = null, startFromRemote = false),
    val refsJson: String? = null,
    /** Null: not known yet. */
    val checkout: DraftCheckout? = null,
    /** The branch the project is being moved to. */
    val switching: String? = null,
    val failure: String? = null,
    /** Null: not read yet. */
    val repositories: List<WorktreeRepository>? = null,
    val chosenRepositories: List<String>? = null,
    /** The last choice of repositories was not saved. */
    val repositoriesFailed: Boolean = false,
    /** The project is still being cloned, or that failed. */
    val clone: CloneBanner? = null,
    val cloneFailure: Pair<CloneAct, String>? = null,
) {
    /** A folder without Git has no branch to choose. Not known yet counts as one that has. */
    val hasBranches: Boolean get() = project != null && checkout?.isRepository != false
    fun branches(query: String = ""): DraftBranches =
        draftBranches(draft, refsJson, checkout?.branch, project?.rootPath.orEmpty(), project?.defaultBranch, query)
    val selection: RepositorySelection? get() = repositories?.takeIf { it.size > 1 }?.let { repositorySelection(it, chosenRepositories) }
}

enum class CloneAct { Cancel, Retry, Remove }

/** The place of the next new chat, shared by the page, its sheets and its menus. One for the app. */
class NewChatPlace(private val repo: FondationRepository, private val api: DaemonApi) {
    private val _state = MutableStateFlow(PlaceState())
    val state: StateFlow<PlaceState> = _state.asStateFlow()

    /** Another project starts from its own checkout again. */
    fun choose(projectId: String?) {
        val project = repo.shell.value?.projects?.firstOrNull { it.id == projectId }
        _state.update { if (it.project?.id == project?.id) it.copy(project = project) else PlaceState(project) }
    }

    /** Reads the branches, the repositories and the clone of the project while the page is on screen. */
    suspend fun follow() = coroutineScope {
        launch {
            combine(_state.map { it.project?.id }, repo.connection.map { it == ConnectionState.ONLINE }) { id, online -> id.takeIf { online } }.distinctUntilChanged().collectLatest { id ->
                if (id == null) return@collectLatest
                readGit(id)
                readRepositories(id)
                watchClone(id)
            }
        }
    }

    private fun edit(projectId: String, change: PlaceState.() -> PlaceState) = _state.update { if (it.project?.id == projectId) it.change() else it }

    suspend fun readGit(id: String) {
        api.get("/api/projects/$id/git/status").getOrNull()?.takeIf { it.ok }?.let { a -> runCatching { draftCheckout(a.body) }.getOrNull()?.let { c -> edit(id) { copy(checkout = c) } } }
        val refs = api.get("/api/projects/$id/git/refs").getOrNull()?.takeIf { it.ok }?.body
        edit(id) { copy(refsJson = refs ?: refsJson ?: "[]") }
    }

    private suspend fun readRepositories(id: String) {
        val list = api.run(worktreeRepositoriesPlan(id)).getOrNull()?.let { worktreeRepositories(it.status.toUShort(), it.body) }.orEmpty()
        val saved = api.get("/api/projects/$id/worktree-repositories").getOrNull()?.takeIf { it.ok }?.let { a ->
            runCatching { Json.parseToJsonElement(a.body).jsonObject["repositories"]?.jsonArray?.mapNotNull { it.jsonPrimitive.contentOrNull } }.getOrNull()
        }
        edit(id) { copy(repositories = list.filter { it.relativePath != "." || list.size == 1 }, chosenRepositories = saved) }
    }

    private suspend fun watchClone(id: String) {
        while (true) {
            val banner = readClone(id) ?: return
            delay(banner.pollAfterMs.toLong())
        }
    }

    private suspend fun readClone(id: String): CloneBanner? {
        val a = api.get("/api/projects/$id/clone").getOrNull()
        // The machine did not answer: the clone goes on without us.
        if (a == null) return _state.value.clone.takeIf { _state.value.project?.id == id }
        val had = _state.value.clone != null
        val banner = cloneBanner(a.status.toUShort(), a.body, _state.value.project?.name.orEmpty())
        edit(id) { copy(clone = banner) }
        // The folder is there now: its branches can be read.
        if (had && banner == null) { edit(id) { copy(checkout = null, refsJson = null) }; readGit(id) }
        return banner
    }

    suspend fun act(what: CloneAct) {
        val id = _state.value.project?.id ?: return
        val a = when (what) {
            CloneAct.Cancel -> api.post("/api/projects/$id/clone/cancel")
            CloneAct.Retry -> api.post("/api/projects/$id/clone/retry")
            CloneAct.Remove -> api.post("/api/dispatch", buildJsonObject {
                put("idempotency_key", UUID.randomUUID().toString())
                putJsonObject("command") { put("type", "delete_project"); put("project_id", id) }
            }.toString())
        }.getOrNull()
        if (a?.ok != true) {
            val said = a?.body?.trim()?.takeIf { it.isNotEmpty() && what != CloneAct.Remove }
            return edit(id) { copy(cloneFailure = what to (said ?: "An error occurred.")) }
        }
        if (what == CloneAct.Remove) { repo.call { refreshShell() }; choose(null) } else readClone(id)
    }

    fun cloneFailureSeen() = _state.update { it.copy(cloneFailure = null) }

    fun setWorktree(on: Boolean) = _state.update { it.copy(draft = it.draft.copy(worktree = on)) }
    fun setFromRemote(on: Boolean) = _state.update { it.copy(draft = it.draft.copy(startFromRemote = on)) }

    /** Picks a branch: kept for a worktree, checked out at once otherwise. True when the sheet can close. */
    suspend fun pick(name: String): Boolean {
        val s = _state.value
        val id = s.project?.id ?: return false
        if (s.draft.worktree) {
            edit(id) { copy(draft = draftPickBranch(draft, refsJson.orEmpty(), name)) }
            return true
        }
        return switchTo(id, name)
    }

    /** Checks a branch out in the project and starts the next chat on it. */
    suspend fun switchTo(id: String, name: String): Boolean {
        choose(id)
        edit(id) { copy(switching = name) }
        val a = api.run(draftSwitchPlan(id, name)).getOrNull()
        val failure = draftSwitchFailure((a?.status ?: 0).toUShort(), a?.body.orEmpty())
        edit(id) { copy(switching = null, failure = failure, draft = if (failure == null) DraftBranch(worktree = false, branch = name, startFromRemote = false) else draft) }
        if (failure == null) readGit(id)
        return failure == null
    }

    fun failureSeen() = _state.update { it.copy(failure = null, repositoriesFailed = false) }

    /** Saved before the chat starts: the worktree takes them as they are then. */
    suspend fun setRepositories(paths: List<String>) {
        val id = _state.value.project?.id ?: return
        val before = _state.value.chosenRepositories
        edit(id) { copy(chosenRepositories = paths) }
        val body = buildJsonObject { putJsonArray("repositories") { paths.forEach { add(it) } } }.toString()
        if (api.run(CallPlan(RequestMethod.PUT, "/api/projects/$id/worktree-repositories", emptyList(), body, 20_000uL)).getOrNull()?.ok != true) edit(id) { copy(chosenRepositories = before, repositoriesFailed = true) }
    }
}
