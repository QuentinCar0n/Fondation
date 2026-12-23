package app.fondation.android.ui.palette

import androidx.lifecycle.viewModelScope
import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import app.fondation.android.data.UiException
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.testSettings
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView

@OptIn(ExperimentalCoroutinesApi::class)
class PaletteTest {
    private val shell = ShellView(
        "Studio", listOf(ProjectView("p1", "Demo app", "/work/demo")),
        listOf(ThreadView("t1", "p1", "Fix the build", "idle", 1), ThreadView("t2", "p1", "", "running", 2)), 0u,
    )

    private fun context(advanced: Boolean = false, open: String? = null, shell: ShellView? = this.shell) = PaletteContext(shell, advanced, true, open)
    private fun titles(c: PaletteContext) = paletteItems(c).map { it.title }

    @BeforeTest fun main() = Dispatchers.setMain(Dispatchers.Unconfined)
    private val opened = mutableListOf<PaletteViewModel>()

    /** A search still waiting must not wake up in the next test. */
    @AfterTest fun noMain() { opened.forEach { it.viewModelScope.cancel() }; Dispatchers.resetMain() }

    @Test fun theSimpleModeHasTheShortList() {
        assertEquals(
            listOf("New chat in…", "Add project", "Open settings", "Appearance", "Usage", "Archived chats", "Demo app", "Untitled thread", "Fix the build"),
            titles(context()),
        )
    }

    @Test fun theAdvancedModeAddsItsCommandsAndThoseOfTheOpenThread() {
        val open = titles(context(advanced = true, open = "t1"))
        assertEquals(listOf("New thread in Demo app", "New thread in…", "Add project"), open.take(3))
        assertTrue("Stop grouping chats by project" in open)
        assertEquals(
            listOf("Go to file", "Agents", "Open terminal", "Review changes", "Copy PR link or thread", "Share with guest", "Continue on another machine"),
            open.dropWhile { it != "Go to file" }.take(7),
        )
        // A thread that works cannot move to another machine.
        assertFalse("Continue on another machine" in titles(context(advanced = true, open = "t2")))
    }

    @Test fun detailsNameTheProjectAndTheMachine() {
        val items = paletteItems(context()).associateBy { it.id }
        assertEquals("New thread · Studio", items["project:p1"]?.detail)
        assertEquals("DA", items["project:p1"]?.monogram)
        assertEquals("Demo app · Studio", items["thread:t1"]?.detail)
    }

    @Test fun theOpenThreadIsNotListedUntilItIsSearched() {
        assertFalse(paletteResults("", context(open = "t1"), emptyList()).any { it.id == "thread:t1" })
        assertEquals(listOf("thread:t1"), paletteResults("fix the", context(open = "t1"), emptyList()).map { it.id })
        assertTrue(paletteResults(">", context(), emptyList()).all { it.kind == PaletteKind.Command })
    }

    @Test fun messageHitsComeLastOncePerThread() {
        val hits = listOf(MessageHit("t1", "the build", "user"), MessageHit("t1", "again", "user"), MessageHit("t2", "a build", "agent"), MessageHit("gone", "build", null))
        val found = paletteResults("build", context(), hits)
        assertEquals(listOf("thread:t1" to null, "thread:t2" to "a build"), found.map { it.id to it.snippet })
    }

    private object NoDaemonApi : DaemonApi {
        private val offline = Result.failure<DaemonAnswer>(UiException(UiError.Network))
        override suspend fun get(path: String, query: Map<String, String>) = offline
        override suspend fun post(path: String, json: String) = offline
    }

    private object NoStore : SecureStore {
        override fun get(key: String): String? = null
        override fun set(key: String, value: String) {}
        override fun remove(key: String) {}
    }

    private fun viewModel(api: DaemonApi): PaletteViewModel {
        val repo = FondationRepository({ FakeCoreClient().apply { shellValue = shell } }, CoroutineScope(SupervisorJob() + Dispatchers.Default), NoStore)
        runBlocking { repo.call { }; withTimeout(5_000) { repo.shell.first { it != null } } }
        return PaletteViewModel(repo, testSettings(), api, null).also { opened += it }
    }

    @Test fun theSelectionTurnsAroundAndTypingResetsIt() = runBlocking {
        val vm = viewModel(NoDaemonApi)
        val count = withTimeout(5_000) { vm.state.first { it.results.isNotEmpty() } }.results.size
        vm.move(-1)
        assertEquals(count - 1, vm.state.value.selected)
        vm.move(1)
        assertEquals(0, vm.state.value.selected)
        vm.move(1)
        vm.onQuery("u")
        assertEquals(0, vm.state.value.selected)
        assertFalse(vm.state.value.searching)
    }

    @Test fun messagesAreAskedToTheMachine() = runBlocking {
        val asked = mutableListOf<String>()
        val vm = viewModel(object : DaemonApi {
            override suspend fun get(path: String, query: Map<String, String>): Result<DaemonAnswer> {
                asked += "$path ${query["q"]}"
                return Result.success(DaemonAnswer(200, """[{"thread_id":"t2","thread_title":"","ordinal":3,"snippet":"zebra here","score_millis":1,"source":"agent"}]"""))
            }
            override suspend fun post(path: String, json: String) = error("not used")
        })
        vm.onQuery("zebra")
        assertTrue(vm.state.value.searching)
        val state = withTimeout(5_000) { vm.state.first { it.results.isNotEmpty() && !it.searching } }
        assertEquals(listOf("/api/search zebra"), asked)
        assertEquals("zebra here", state.results.single().snippet)
    }

    @Test fun aSearchThatFailsSaysSo() = runBlocking {
        val vm = viewModel(NoDaemonApi)
        vm.onQuery("zebra")
        val state = withTimeout(5_000) { vm.state.first { it.searchFailed } }
        assertTrue(state.results.isEmpty() && !state.searching)
    }

    @Test fun groupingIsFlippedInPlace() = runBlocking {
        val settings = testSettings()
        val repo = FondationRepository({ FakeCoreClient() }, CoroutineScope(SupervisorJob() + Dispatchers.Default), NoStore)
        PaletteViewModel(repo, settings, NoDaemonApi, null).also { opened += it }.toggleGrouping()
        assertFalse(settings.bool(SettingKeys.GROUP_BY_PROJECT))
    }
}
