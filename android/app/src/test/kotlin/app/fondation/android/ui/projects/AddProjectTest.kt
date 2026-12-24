package app.fondation.android.ui.projects

import androidx.lifecycle.ViewModel
import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.MemoryStore
import app.fondation.android.data.UiError
import app.fondation.android.data.UiException
import app.fondation.android.support.endViewModels
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.CloneTarget

@OptIn(ExperimentalCoroutinesApi::class)
class AddProjectTest {
    /** Answers by "GET /path?query" or "POST /path"; no answer for anything else. */
    private class Api : DaemonApi {
        val answers = HashMap<String, DaemonAnswer>()
        val asked = CopyOnWriteArrayList<String>()
        val bodies = CopyOnWriteArrayList<String>()
        var gate: CompletableDeferred<Unit>? = null
        private fun answer(key: String): Result<DaemonAnswer> { asked += key; return answers[key]?.let { Result.success(it) } ?: Result.failure(UiException(UiError.Network)) }
        override suspend fun get(path: String, query: Map<String, String>): Result<DaemonAnswer> {
            if (path.endsWith("/github-repo")) gate?.await()
            return answer("GET $path" + query.entries.joinToString("&", if (query.isEmpty()) "" else "?") { "${it.key}=${it.value}" })
        }
        override suspend fun post(path: String, json: String): Result<DaemonAnswer> { bodies += json; return answer("POST $path") }
        fun ok(key: String, body: String = "{}") { answers[key] = DaemonAnswer(200, body) }
        fun no(key: String, status: Int, body: String) { answers[key] = DaemonAnswer(status, body) }
    }

    private val api = Api()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val repo = FondationRepository({ FakeCoreClient() }, scope, MemoryStore())
    private val dispatcher = StandardTestDispatcher()
    private val models = ArrayList<ViewModel>()
    private fun <T : ViewModel> T.kept(): T = also { models += it }

    @BeforeTest fun setUp() = Dispatchers.setMain(dispatcher)
    @AfterTest fun tearDown() = endViewModels(dispatcher, scope, models)

    private fun TestScope.settle(cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) {
            advanceUntilIdle()
            testScheduler.runCurrent() // The collectors run in the background scope, which "idle" leaves out.
            check(System.nanoTime() < end) { "condition not reached, asked=${api.asked}" }
            if (!cond()) Thread.sleep(2)
        }
    }

    private fun <T> TestScope.collect(flow: Flow<T>) = CopyOnWriteArrayList<T>().also { list -> backgroundScope.launch { flow.collect { list += it } } }

    @Test fun aNewProjectGoesInProjectsAndOpens() = runTest(dispatcher) {
        api.ok("GET /api/sources/browse?path=~/Projects", """{"path":"/home/dev/Projects","home":"/home/dev","exists":false,"entries":[]}""")
        api.ok("GET /api/sources/browse", """{"path":"/home/dev","parent":"/home","home":"/home/dev","exists":true,"entries":[]}""")
        api.ok("POST /api/sources/new-project", """{"project_id":"p9"}""")
        val vm = NewProjectViewModel(repo, api).kept()
        val added = collect(vm.added)
        settle { vm.state.value.root != null }
        assertNull(vm.state.value.path)
        vm.create()
        vm.onName(" kiwi ")
        assertEquals("/home/dev/Projects/kiwi", vm.state.value.path)
        vm.create()
        settle { added.isNotEmpty() }
        assertEquals(listOf("p9"), added.toList())
        assertEquals(listOf("""{"parent":"/home/dev/Projects","name":"kiwi"}"""), api.bodies.toList())
    }

    @Test fun aRepositoryThatFailsStillOpensTheProject() = runTest(dispatcher) {
        api.ok("GET /api/sources/browse?path=~/Projects", """{"path":"/p","exists":true}""")
        api.ok("GET /api/sources/github-repos?limit=1", "[]")
        api.ok("POST /api/sources/new-project", """{"project_id":"p9"}""")
        api.no("POST /api/projects/p9/git/publish", 409, "The name is taken.")
        val vm = NewProjectViewModel(repo, api).kept()
        val added = collect(vm.added)
        settle { vm.state.value.github && vm.state.value.root != null }
        vm.onName("kiwi")
        vm.onPublish(true)
        vm.create()
        settle { vm.state.value.unpublished != null }
        assertEquals("p9" to "The name is taken.", vm.state.value.unpublished)
        assertTrue(added.isEmpty())
        vm.openUnpublished()
        settle { added.isNotEmpty() }
    }

    @Test fun aRefusalShowsTheWordsOfTheMachine() = runTest(dispatcher) {
        api.ok("GET /api/sources/browse?path=~/Projects", """{"path":"/p","exists":true}""")
        val vm = NewProjectViewModel(repo, api).kept()
        settle { vm.state.value.root != null }
        vm.onName("kiwi")
        vm.create()
        settle { vm.state.value.error != null }
        assertEquals("Could not reach the environment.", vm.state.value.error)
        api.no("POST /api/sources/new-project", 400, "This folder already exists.\n")
        vm.create()
        settle { vm.state.value.error == "This folder already exists." }
        api.no("POST /api/sources/new-project", 500, "")
        vm.create()
        settle { vm.state.value.error == "Request failed." }
    }

    @Test fun anEmptyPathIsTheHomeFolderAndTheRightIsAskedAgain() = runTest(dispatcher) {
        api.ok("GET /api/sources/browse", """{"path":"/home/dev","home":"/home/dev","exists":true,"entries":[{"name":"src","path":"/home/dev/src"}]}""")
        api.ok("GET /api/sources/browse?path=~/src", """{"path":"/home/dev/src","exists":true}""")
        val vm = FolderViewModel(repo, api, FolderUse.Add).kept()
        settle { vm.state.value.path == "/home/dev" }
        vm.onPath("~/src")
        api.ok("GET /api/connection/scopes", """{"scopes":["orchestration:read"]}""")
        vm.submit()
        settle { vm.state.value.notAdded != null }
        assertEquals("/home/dev/src", vm.state.value.notAdded)
        assertTrue(api.asked.none { it.startsWith("POST") })
    }

    @Test fun aThreadMovesInTheClonedProjectAndOnlyTheMoveIsTriedAgain() = runTest(dispatcher) {
        api.ok("GET /api/sources/browse", """{"path":"/home/dev","exists":true}""")
        api.ok("POST /api/sources/clone", """{"project_id":"p2"}""")
        api.no("POST /api/shell/threads/t1/move", 409, "The thread works.")
        val vm = FolderViewModel(repo, api, FolderUse.Clone(CloneTarget("https://h/a/r.git", "a/r", "r"), "t1")).kept()
        val done = collect(vm.done)
        settle { vm.state.value.path.isNotEmpty() }
        vm.submit()
        settle { vm.state.value.error == "The thread works." }
        assertEquals("p2", vm.state.value.clonedProject)
        api.ok("POST /api/shell/threads/t1/move")
        vm.submit()
        settle { done.isNotEmpty() }
        assertEquals(FolderDone.Moved("t1"), done.single())
        assertEquals(1, api.asked.count { it == "POST /api/sources/clone" })
    }

    @Test fun aCloneSuggestsTheAppOnlyWhereItIsMissing() = runTest(dispatcher) {
        api.ok("GET /api/sources/browse", """{"path":"/home/dev","exists":true}""")
        api.ok("POST /api/sources/clone-background", """{"project_id":"p2"}""")
        api.ok("GET /api/github-app", """{"signedIn":true,"appName":"Fondation Dev","installUrl":"https://github.com/apps/x/installations/new"}""")
        api.ok("GET /api/github-app/reach?repository=org/repo", """{"reach":"not-covered"}""")
        val suggested = CopyOnWriteArrayList<AppAccessSuggestion>()
        val vm = FolderViewModel(repo, api, FolderUse.Clone(CloneTarget("git@github.com:org/repo.git", "org/repo", "repo"), null)) { suggested += it }.kept()
        val done = collect(vm.done)
        settle { vm.state.value.path.isNotEmpty() }
        vm.submit()
        settle { done.isNotEmpty() }
        assertEquals(AppAccessSuggestion("Fondation Dev", "org", "org/repo", "https://github.com/apps/x/installations/new"), suggested.single())
    }

    @Test fun typingEndsALookup() = runTest(dispatcher) {
        val vm = LookupViewModel(api, github = true).kept()
        val found = collect(vm.found)
        vm.onInput("repo")
        vm.submit()
        assertEquals("Enter the repository as owner/repo.", vm.state.value.error)
        api.gate = CompletableDeferred()
        api.ok("GET /api/sources/github-repo?repo=org/repo", """{"name_with_owner":"Org/Repo","url":"https://github.com/Org/Repo"}""")
        vm.onInput("org/repo")
        vm.submit()
        assertTrue(vm.state.value.looking)
        vm.onInput("org/repo2")
        api.gate!!.complete(Unit)
        advanceUntilIdle()
        assertTrue(!vm.state.value.looking && found.isEmpty())
        vm.onInput("org/repo")
        vm.submit()
        settle { found.isNotEmpty() }
        assertEquals(CloneTarget("https://github.com/Org/Repo.git", "Org/Repo", "Repo"), found.single())
        vm.onInput("org/none")
        vm.submit()
        settle { vm.state.value.error == "Could not reach the environment." }
    }
}
