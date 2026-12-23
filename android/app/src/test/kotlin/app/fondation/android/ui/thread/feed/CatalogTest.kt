package app.fondation.android.ui.thread.feed

import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.testSettings
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import uniffi.fondation_client_core.TimelineToolCalls

class FakeDaemon(private val answers: MutableMap<String, DaemonAnswer> = HashMap()) : DaemonApi {
    val calls = CopyOnWriteArrayList<Pair<String, String?>>()
    fun answer(path: String, body: String, status: Int = 200) { answers[path] = DaemonAnswer(status, body) }
    override suspend fun get(path: String, query: Map<String, String>): Result<DaemonAnswer> { calls += path to null; return give(path) }
    override suspend fun post(path: String, json: String): Result<DaemonAnswer> { calls += path to json; return give(path) }
    override suspend fun put(path: String, json: String) = post(path, json)
    override suspend fun patch(path: String, json: String) = post(path, json)
    private fun give(path: String) = answers[path]?.let { Result.success(it) } ?: Result.failure(java.io.IOException("down"))
}

class CatalogTest {
    private val api = FakeDaemon()

    @Test fun readsTheAccountsTheSkillsAndTheRights() = runTest {
        api.answer("/api/providers", """[{"instance_id":"claude-default","label":"Claude","driver_kind":"claude","models":[{"id":"s","label":"Sonnet"}]}]""")
        api.answer("/api/composer/catalog", """{"skills":[{"name":"release-notes","description":"Writes them","path":"/s/SKILL.md"}]}""")
        api.answer("/api/connection/scopes", """{"scopes":["filesystem:read"]}""")
        val c = CatalogLoader(api).load(ThreadCatalog(), "p1")
        assertEquals("Claude", c.providers.single().label)
        assertEquals("Sonnet", c.models.single().label)
        assertEquals(SkillInfo("release-notes", "Writes them", "/s/SKILL.md"), c.skills.single())
        assertFalse(c.canOperate)
        assertTrue(c.canReadFiles)
    }

    @Test fun anOlderMachineGivesEveryRightAndKeepsWhatWasKnown() = runTest {
        api.answer("/api/connection/scopes", "", 404)
        val before = ThreadCatalog(skills = listOf(SkillInfo("a", "", "")))
        val c = CatalogLoader(api).load(before, "p1")
        assertTrue(c.canOperate)
        assertEquals(before.skills, c.skills)
    }

    @Test fun theSettingsOfThePhoneGoToTheTimeline() {
        val settings = testSettings()
        assertEquals(TimelineToolCalls.SHOW_ALL, settings.feedSettings(ThreadCatalog()).timeline.toolCalls)
        assertTrue(settings.feedSettings(ThreadCatalog()).timeline.simpleMode)
        settings.set(app.fondation.android.data.SettingKeys.UI_MODE, "advanced")
        assertFalse(settings.feedSettings(ThreadCatalog()).timeline.simpleMode)
    }
}
