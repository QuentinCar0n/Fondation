package app.fondation.android.ui.shell

import app.fondation.android.data.SettingsStore
import app.fondation.android.data.testSettings
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.recentThreads

class LaunchRoutesTest {
    private var clock = 10_000.0
    private val settings = testSettings()
    private fun routes(store: SettingsStore = settings, draft: (String?) -> Boolean = { false }) = LaunchRoutes(store, draft) { clock }.also { it.begin() }
    private fun shell(status: String = "idle") = ShellView("Studio", listOf(ProjectView("p1", "Demo", "/d")), listOf(ThreadView("t1", "p1", "Hi", status, 1)), 0u)
    private val onThread = ShellState(chats = listOf(Route.Thread("t1")))

    @Test fun theFirstLaunchStartsOnANewChat() = assertEquals(emptyList<Route>() to null, routes().opening())

    @Test fun aKillBringsTheThreadBackAndACleanEndDoesNot() {
        routes().record(onThread, shell())
        // No clean end: the process was killed on the thread.
        assertEquals(listOf<Route>(Route.Thread("t1")) to "p1", routes().opening())
        routes().toBackground(onThread)
        clock += 700
        assertEquals(emptyList<Route>() to "p1", routes().opening())
    }

    @Test fun anEvictionWithinTenMinutesBringsTheThreadBack() {
        val r = routes()
        r.record(onThread, shell())
        r.toBackground(onThread)
        clock += 500
        assertEquals(listOf<Route>(Route.Thread("t1")), routes().opening().first)
    }

    @Test fun theSettingPicksTheScreen() {
        val r = routes()
        r.record(onThread, shell())
        r.toBackground(onThread)
        clock += 5_000
        settings.set("fondation.mobile.openOnLaunch", "last-chat")
        assertEquals(listOf<Route>(Route.Thread("t1")), routes().also { it.toBackground(onThread); clock += 700 }.let { routes() }.opening().first)
        settings.set("fondation.mobile.openOnLaunch", "chat-list")
        routes().toBackground(onThread)
        clock += 700
        assertEquals(listOf<Route>(Route.ChatsList), routes().opening().first)
    }

    @Test fun anUnsentDraftComesBackWithItsProject() {
        val r = routes()
        r.record(ShellState(chats = listOf(Route.Draft("p7"))), shell())
        assertEquals(emptyList<Route>() to "p7", routes(draft = { it == "p7" }).opening())
    }

    @Test fun aLongAbsenceGoesBackToTheOpeningScreen() {
        val r = routes()
        r.toBackground(onThread)
        clock += 601
        assertTrue(r.toForeground(onThread, shell()))
        // Once: the next return starts counting again.
        assertFalse(r.toForeground(onThread, shell()))
    }

    @Test fun aReturnStaysOnLiveWorkOnADraftAndAfterALink() {
        fun back(before: ShellState, after: ShellState, status: String = "idle"): Boolean {
            val r = routes()
            r.toBackground(before)
            clock += 601
            return r.toForeground(after, shell(status))
        }
        assertFalse(back(onThread, onThread, "running"))
        assertFalse(back(ShellState(), ShellState()))
        assertFalse(back(ShellState(chats = listOf(Route.Draft(null))), ShellState(chats = listOf(Route.Draft(null)))))
        assertFalse(back(onThread, ShellState(chats = listOf(Route.Thread("t2")))))
        assertTrue(back(onThread, onThread))
    }

    @Test fun openedThreadsGoInTheMenuOfTheAppIcon() {
        val r = routes()
        r.record(onThread, shell())
        r.record(ShellState(chats = listOf(Route.Thread("t2"))), shell())
        r.record(ShellState(chats = listOf(Route.Health)), shell())
        assertEquals(listOf("t2", "t1"), recentThreads(settings.state))
    }
}
