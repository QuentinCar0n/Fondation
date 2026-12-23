package app.fondation.android.ui.shell

import androidx.lifecycle.viewModelScope
import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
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
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView

@OptIn(ExperimentalCoroutinesApi::class)
class ChooseProjectTest {
    private object NoStore : SecureStore {
        override fun get(key: String): String? = null
        override fun set(key: String, value: String) {}
        override fun remove(key: String) {}
    }

    private class Api(private val answer: Result<DaemonAnswer>) : DaemonApi {
        val posts = mutableListOf<String>()
        override suspend fun get(path: String, query: Map<String, String>) = error("not used")
        override suspend fun post(path: String, json: String): Result<DaemonAnswer> { posts += path; return answer }
    }

    @BeforeTest fun main() = Dispatchers.setMain(Dispatchers.Unconfined)
    private val opened = mutableListOf<ChooseProjectViewModel>()
    @AfterTest fun noMain() { opened.forEach { it.viewModelScope.cancel() }; Dispatchers.resetMain() }

    private fun project(id: String, name: String) = ProjectView(id, name, "/src/$name")

    private fun viewModel(shell: ShellView?, online: Boolean = true, api: Api = Api(Result.success(DaemonAnswer(200, """{"project_id":"prj_no_project"}""")))): ChooseProjectViewModel {
        val fake = FakeCoreClient().apply { shellValue = shell; state = if (online) ConnectionState.ONLINE else ConnectionState.OFFLINE }
        val repo = FondationRepository({ fake }, CoroutineScope(SupervisorJob() + Dispatchers.Default), NoStore)
        runBlocking { repo.call { } }
        return ChooseProjectViewModel(repo, api).also { opened += it }
    }

    private fun ChooseProjectViewModel.await(test: (ChooseProjectState) -> Boolean) = runBlocking { withTimeout(5_000) { state.first(test) } }

    @Test fun theProjectUsedLastIsFirstAndTheMachinesOwnIsNotListed() {
        val shell = ShellView("m", listOf(project("a", "Alpha"), project("b", "Beta"), project("prj_no_project", "No project")), listOf(ThreadView("t", "b", "", "idle", 9)), 0u)
        val vm = viewModel(shell)
        assertEquals(listOf("b", "a"), vm.await { it.projects.isNotEmpty() }.projects.map { it.id })
        vm.onQuery("ALP")
        assertEquals(listOf("a"), vm.await { it.query == "ALP" }.projects.map { it.id })
        vm.onQuery("/src/b")
        assertEquals(listOf("b"), vm.await { it.query == "/src/b" }.projects.map { it.id })
        vm.onQuery("zzz")
        assertTrue(vm.await { it.query == "zzz" }.noMatch)
    }

    @Test fun anEmptyListIsBelievedOnlyFromAFreshAnswer() {
        val empty = ShellView("m", emptyList(), emptyList(), 0u)
        assertTrue(viewModel(null).state.value.loading)
        assertTrue(viewModel(empty, online = false).also { it.refresh(byHand = false) }.state.value.loading)
        val vm = viewModel(empty)
        assertTrue(vm.state.value.loading)
        vm.refresh(byHand = false)
        vm.await { !it.loading }
    }

    @Test fun aChatWithoutAProjectAsksTheMachineForItsOwn() = runBlocking {
        val api = Api(Result.success(DaemonAnswer(200, """{"project_id":"prj_no_project"}""")))
        val vm = viewModel(ShellView("m", listOf(project("a", "Alpha")), emptyList(), 0u), api = api)
        vm.startWithoutProject()
        assertEquals("prj_no_project", withTimeout(5_000) { vm.scratch.first() })
        assertEquals(listOf("/api/shell/no-project"), api.posts)
    }

    @Test fun aRefusalIsTold() {
        val vm = viewModel(ShellView("m", listOf(project("a", "Alpha")), emptyList(), 0u), api = Api(Result.success(DaemonAnswer(500, ""))))
        vm.startWithoutProject()
        assertEquals("The folder for threads without a project could not be created (HTTP 500).", vm.await { it.failure != null }.failure)
        vm.failureSeen()
        assertEquals(null, vm.state.value.failure)
    }
}
