package app.fondation.android.data

import app.fondation.android.ui.shell.PromptLinks
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.runBlocking
import uniffi.fondation_client_core.AppLink
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.themeSettings

class MachineCallsTest {
    private val fake = FakeCoreClient()
    private val repo = FondationRepository({ fake }, CoroutineScope(SupervisorJob() + Dispatchers.Default), MemoryStore())
    private val api = CoreDaemonApi(repo)
    private fun answers(vararg bodies: Pair<String, String>) {
        val map = mapOf(*bodies)
        fake.requestImpl = { _, path, _ -> map[path]?.let { JsonResponse(200u, it, null, emptyList()) } ?: JsonResponse(404u, null, "no", emptyList()) }
    }

    @Test fun aRefusalIsAnAnswer() = runBlocking {
        answers("/api/x" to "{}")
        assertEquals(DaemonAnswer(200, "{}"), api.get("/api/x", mapOf("q" to "a b")).getOrThrow())
        assertEquals(DaemonAnswer(404, "no"), api.post("/api/y").getOrThrow())
        assertEquals(listOf("GET /api/x?q=a b", "POST /api/y"), fake.requests)
    }

    @Test fun theSharedThemeAndTheImportedSettingsAreTaken() = runBlocking {
        val settings = testSettings()
        val sync = MachineSync(repo, api, settings)
        answers(
            "/api/kv/settings.appTheme" to """{"theme":"claude","claudeSerif":false}""",
            "/api/kv/import.source.clientPrefs" to """{"import_id":"i1","ios":{"fondation.mobile.boringSidebar":false,"fondation.mobile.lastRoute.kind":"list"}}""",
        )
        sync.pull()
        assertEquals("claude" to false, themeSettings(settings.state).let { it.theme to it.claudeSerif })
        assertEquals(false, settings.bool(SettingKeys.GROUP_BY_PROJECT))
        // What the app keeps for itself is not a setting an import can carry.
        assertEquals(null, settings.state.setting("fondation.mobile.lastRoute.kind"))
        // The same import is not applied over what the user chose since.
        settings.set(SettingKeys.GROUP_BY_PROJECT, true)
        sync.pull()
        assertEquals(true, settings.bool(SettingKeys.GROUP_BY_PROJECT))
    }

    @Test fun aMachineWithoutAThemeChangesNothing() = runBlocking {
        val settings = testSettings()
        settings.set("fondation.theme", "codex")
        MachineSync(repo, api, settings).pull()
        assertEquals("codex", themeSettings(settings.state).theme)
    }

    @Test fun aPromptLinkFindsItsProjectByTheRemote() = runBlocking {
        answers(
            "/api/projects/a/clone-source" to """{"remote_url":null}""",
            "/api/projects/b/clone-source" to """{"remote_url":"git@github.com:Acme/App.git"}""",
            "/api/mobile/projects/b/prs/7" to "{}",
        )
        val links = PromptLinks(api)
        val projects = listOf("a", "b", "c").map { ProjectView(it, it, "/$it") }
        assertEquals("b", links.project("acme/app", projects))
        assertEquals(null, links.project("acme/other", projects))
        assertEquals(PromptLinks.NOTICE, links.notice(AppLink.Prompt("x", "acme/app", 7u), "b"))
        assertTrue(links.notice(AppLink.Prompt("x", "acme/app", 8u), "b").endsWith("Pull request #8 could not be loaded, so this task starts from your default branch."))
    }
}
