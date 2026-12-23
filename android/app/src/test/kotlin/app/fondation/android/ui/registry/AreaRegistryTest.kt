package app.fondation.android.ui.registry

import app.fondation.android.ui.allAreas
import app.fondation.android.ui.appAreas
import app.fondation.android.ui.shell.Presentation
import app.fondation.android.ui.shell.Route
import kotlin.reflect.KClass
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import uniffi.fondation_client_core.TimelineCard
import uniffi.fondation_client_core.TimelineRequestKind

class AreaRegistryTest {
    private fun routes(type: KClass<out Route> = Route::class): List<KClass<out Route>> =
        if (type.isSealed) type.sealedSubclasses.flatMap { routes(it) } else listOf(type)

    @Test fun everyRouteHasAScreen() {
        val areas = appAreas()
        val all = routes().distinct()
        assertTrue(all.size > 100, "${all.size} routes")
        // The pager of the phone and the columns of the tablet are drawn by the frame.
        assertEquals(emptyList(), all.filter { it !in areas.screens }.map { it.simpleName })
    }

    @Test fun everySurfaceOfThePanelHasAnArea() {
        val areas = appAreas()
        assertEquals(PanelSurface.entries, areas.surfaces(advanced = true))
        assertEquals(listOf(PanelSurface.Changes, PanelSurface.Files, PanelSurface.Terminal, PanelSurface.Preview), areas.surfaces(advanced = false))
    }

    @Test fun theSettingsHomeHasTheRowsOfTheIPhone() {
        val groups = appAreas().settingsGroups().mapValues { (_, pages) -> pages.map { it.id } }
        assertEquals(listOf("Fondation Account", "Agents", "Usage & limits", "Environments"), groups[SettingsGroup.Account])
        assertEquals(listOf("Notifications", "General", "Projects", "Extensions", "Archive"), groups[SettingsGroup.App])
        assertEquals(listOf("Advanced", "Help", "About"), groups[SettingsGroup.More])
    }

    @Test fun thePagesThePaletteOpensExist() {
        val areas = appAreas()
        for (id in listOf("Appearance", "Thread rows", "Environments", "Scheduled tasks", "Archive", "Workflows", "Navigation tabs")) assertNotNull(areas.settingsPage(id), id)
    }

    @Test fun aSecondRegistrationIsRefused() {
        val twice = allAreas + Area("copy") { screen<Route.Terminal> { } }
        assertFailsWith<IllegalStateException> { AreaRegistry(twice) }
    }

    @Test fun theFirstRowInOrderDrawsTheItem() {
        val special = Area("special") { timelineRow("mine", order = 10, matches = { it is TimelineCard.FileChange && it.path == "!" }) { _, _ -> } }
        val areas = AreaRegistry(allAreas + special)
        fun file(path: String) = TimelineCard.FileChange(path, 1u, 0u)
        assertEquals("mine", areas.row(file("!"))?.id)
        assertEquals("file", areas.row(file("a.kt"))?.id)
        assertEquals("nothing", areas.row(TimelineCard.Empty)?.id)
        fun request(kind: TimelineRequestKind) = areas.row(TimelineCard.Request(kind, "r"))?.id
        assertEquals("approval-card", request(TimelineRequestKind.APPROVAL))
        assertEquals("secret", request(TimelineRequestKind.SECRET))
        assertEquals("feedback-card", request(TimelineRequestKind.FEEDBACK))
    }

    @Test fun sheetsKnowTheyAreSheets() {
        assertEquals(Presentation.Sheet, Route.GitOverview("t").presentation)
        assertEquals(Presentation.MediumSheet, Route.GuestShare("t").presentation)
        assertEquals(Presentation.Cover, Route.Welcome.presentation)
        assertEquals(Presentation.Push, Route.Thread("t").presentation)
    }
}
