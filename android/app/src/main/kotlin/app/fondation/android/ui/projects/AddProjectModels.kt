package app.fondation.android.ui.projects

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.CloneTarget
import uniffi.fondation_client_core.ConnectionRights
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.cloneTarget
import uniffi.fondation_client_core.connectionAllows
import uniffi.fondation_client_core.typedGithubRepository

private val AllRights = ConnectionRights(null, true)
private fun ConnectionRights.canClone() = canOperateThreads && connectionAllows(this, "source-control:write")
private fun ConnectionRights.canBrowse() = connectionAllows(this, "filesystem:read")

data class SourceState(
    val machine: String = "", val hasShell: Boolean = false, val online: Boolean = false, val tried: Boolean = false,
    val canAdd: Boolean = true, val canClone: Boolean = true, val github: Boolean = false, val probing: Boolean = true,
)

/** The first page: which ways to add a project this connection has. */
class SourceViewModel(repo: FondationRepository, api: DaemonApi) : ViewModel() {
    private data class Probe(val rights: ConnectionRights = AllRights, val github: Boolean = false, val probing: Boolean = true)
    private val calls = ProjectCalls(api)
    private val probe = MutableStateFlow(Probe())

    val state: StateFlow<SourceState> = combine(repo.shell, repo.connection, probe) { shell, connection, p ->
        SourceState(
            shell?.environmentName.orEmpty(), shell != null, connection == ConnectionState.ONLINE, connection != ConnectionState.CONNECTING,
            p.rights.canOperateThreads, p.rights.canClone(), p.github, p.probing,
        )
    }.stateIn(viewModelScope, SharingStarted.Eagerly, SourceState())

    init {
        viewModelScope.launch {
            // Again when the machine comes back: nothing answered while it was away.
            repo.connection.collect {
                if (it != ConnectionState.ONLINE) { probe.update { p -> p.copy(probing = false) }; return@collect }
                probe.update { p -> p.copy(probing = true) }
                val rights = calls.rights()
                probe.value = Probe(rights, calls.githubAvailable(), false)
            }
        }
    }
}

data class NewProjectState(
    val name: String = "", val machine: String? = null, val root: String? = null, val github: Boolean = false, val publish: Boolean = false,
    val busy: Boolean = false, val error: String? = null, /** The project is there, its repository is not: project id and reason. */ val unpublished: Pair<String, String>? = null,
) {
    val path: String? get() = root?.takeIf { name.isNotBlank() }?.let { joined(it, name) }
}

class NewProjectViewModel(private val repo: FondationRepository, api: DaemonApi) : ViewModel() {
    private val calls = ProjectCalls(api)
    private val _state = MutableStateFlow(NewProjectState(machine = repo.shell.value?.environmentName?.ifBlank { null }))
    val state = _state.asStateFlow()
    private val _added = Channel<String>(Channel.BUFFERED)
    val added = _added.receiveAsFlow()

    init {
        viewModelScope.launch {
            val projects = calls.browse("~/Projects")
            val root = if (projects?.exists == true) projects.path else calls.browse(null)?.home?.takeIf { it.isNotEmpty() }?.let { joined(it, "Projects") }
            _state.update { it.copy(root = root, error = if (root == null) "Could not reach the environment." else it.error) }
        }
        viewModelScope.launch { val github = calls.githubAvailable(); _state.update { it.copy(github = github) } }
    }

    fun onName(text: String) = _state.update { it.copy(name = text, error = null) }
    fun onPublish(on: Boolean) = _state.update { it.copy(publish = on) }

    fun create() {
        val s = _state.value
        if (s.busy || s.path == null) return
        _state.update { it.copy(busy = true, error = null) }
        viewModelScope.launch {
            when (val made = calls.create(s.root!!, s.name.trim())) {
                is Added.Refused -> _state.update { it.copy(busy = false, error = made.text) }
                is Added.Project -> {
                    val failure = if (s.publish && s.github) calls.publish(made.id, s.name.trim()) else null
                    if (failure != null) _state.update { it.copy(busy = false, unpublished = made.id to failure) } else finish(made.id)
                }
            }
        }
    }

    /** The failure of the repository was read: the project still opens. */
    fun openUnpublished() {
        val id = _state.value.unpublished?.first ?: return
        _state.update { it.copy(unpublished = null, busy = true) }
        viewModelScope.launch { finish(id) }
    }

    private suspend fun finish(id: String) {
        repo.call { refreshShell() }
        _state.update { it.copy(busy = false) }
        _added.send(id)
    }
}

data class FolderState(
    val path: String = "", val listing: FolderListing? = null, val loading: Boolean = true, val busy: Boolean = false, val error: String? = null,
    val machine: String = "", val online: Boolean = false, val canOperate: Boolean = true, val canBrowse: Boolean = true,
    /** The right to add projects went away meanwhile: where the files are. */
    val notAdded: String? = null, /** Clone only: cloned, not moved yet. */ val clonedProject: String? = null,
)

sealed interface FolderDone {
    data class Project(val id: String) : FolderDone
    data object Folder : FolderDone
    data class Moved(val threadId: String) : FolderDone
}

/** What the folder is for. */
sealed interface FolderUse {
    data object Add : FolderUse
    data class Workspace(val threadId: String, val changeProject: Boolean) : FolderUse
    data class Clone(val target: CloneTarget, val threadId: String?) : FolderUse
}

/** A path and the folders of the machine under it: local folder, folder of a thread, place of a clone. */
class FolderViewModel(
    private val repo: FondationRepository, api: DaemonApi, private val use: FolderUse, start: String = "", private val onAccess: (AppAccessSuggestion) -> Unit = {},
) : ViewModel() {
    private val calls = ProjectCalls(api)
    private val local = MutableStateFlow(FolderState(path = start))
    val state: StateFlow<FolderState> = combine(local, repo.shell, repo.connection) { l, shell, connection ->
        l.copy(machine = shell?.environmentName.orEmpty(), online = connection == ConnectionState.ONLINE)
    }.stateIn(viewModelScope, SharingStarted.Eagerly, local.value)
    private val _done = Channel<FolderDone>(Channel.BUFFERED)
    val done = _done.receiveAsFlow()
    private var listing: Job? = null

    init {
        viewModelScope.launch { rights() }
        browse(start, 0)
    }

    private suspend fun rights(): ConnectionRights = calls.rights().also { r -> local.update { it.copy(canOperate = r.canOperateThreads, canBrowse = r.canBrowse()) } }

    fun onPath(path: String) {
        local.update { it.copy(path = path, error = null) }
        browse(path, PAUSE_MS)
    }

    private fun browse(path: String, pauseMs: Long) {
        listing?.cancel()
        listing = viewModelScope.launch {
            local.update { it.copy(loading = true) }
            delay(pauseMs)
            val found = calls.browse(path.trim())
            // An empty path is the home folder, and the field says so.
            local.update { it.copy(listing = found, loading = false, path = if (it.path.isEmpty()) found?.path.orEmpty() else it.path) }
        }
    }

    fun warningSeen() = local.update { it.copy(notAdded = null) }

    fun submit() {
        val s = local.value
        if (s.busy) return
        local.update { it.copy(busy = true, error = null) }
        viewModelScope.launch {
            val failure = when (use) {
                FolderUse.Add -> add(s.path.trim())
                is FolderUse.Workspace -> calls.setFolder(use.threadId, use.changeProject, absolute(s.path.trim())).also { if (it == null) finish(FolderDone.Folder) }
                is FolderUse.Clone -> if (use.threadId == null) clone(use.target, s.path.trim()) else cloneAndMove(use.target, s.path.trim(), use.threadId)
            }
            local.update { it.copy(busy = false, error = failure) }
        }
    }

    private suspend fun absolute(path: String): String = if (path.startsWith("~")) calls.browse(path)?.path ?: path else path

    private suspend fun add(typed: String): String? {
        val path = absolute(typed)
        // Asked again: the right may have changed since the page opened.
        if (!rights().canOperateThreads) { local.update { it.copy(notAdded = path) }; return null }
        return when (val a = calls.addFolder(path)) { is Added.Refused -> a.text; is Added.Project -> { finish(FolderDone.Project(a.id)); null } }
    }

    private suspend fun clone(target: CloneTarget, parent: String): String? = when (val a = calls.clone(target, parent, background = true)) {
        is Added.Refused -> a.text
        is Added.Project -> {
            calls.appAccess(target.url)?.let(onAccess)
            finish(FolderDone.Project(a.id))
            null
        }
    }

    private suspend fun cloneAndMove(target: CloneTarget, parent: String, threadId: String): String? {
        val project = local.value.clonedProject ?: when (val a = calls.clone(target, parent, background = false)) { is Added.Refused -> return a.text; is Added.Project -> a.id }
        local.update { it.copy(clonedProject = project) }
        calls.moveThread(threadId, project)?.let { return it }
        finish(FolderDone.Moved(threadId))
        return null
    }

    private suspend fun finish(done: FolderDone) { repo.call { refreshShell() }; _done.send(done) }

    private companion object { const val PAUSE_MS = 150L }
}

data class LookupState(val input: String = "", val looking: Boolean = false, val error: String? = null)

/** The address of a repository, or its owner and name on GitHub. */
class LookupViewModel(api: DaemonApi, private val github: Boolean) : ViewModel() {
    private val calls = ProjectCalls(api)
    private val _state = MutableStateFlow(LookupState())
    val state = _state.asStateFlow()
    private val _found = Channel<CloneTarget>(Channel.BUFFERED)
    val found = _found.receiveAsFlow()
    private var looking: Job? = null

    /** Typing ends the search under way. */
    fun onInput(text: String) { stop(); _state.update { it.copy(input = text) } }
    fun stop() { looking?.cancel(); _state.update { it.copy(looking = false) } }

    fun submit() {
        val s = _state.value
        if (s.looking || s.input.isBlank()) return
        _state.update { it.copy(error = null) }
        if (!github) { cloneTarget(s.input)?.let { _found.trySend(it) }; return }
        val repository = typedGithubRepository(s.input) ?: return _state.update { it.copy(error = "Enter the repository as owner/repo.") }
        _state.update { it.copy(looking = true) }
        looking = viewModelScope.launch {
            val answer = calls.lookup(repository)
            _state.update { it.copy(looking = false, error = answer.exceptionOrNull()?.message) }
            answer.getOrNull()?.let { _found.send(it) }
        }
    }
}
