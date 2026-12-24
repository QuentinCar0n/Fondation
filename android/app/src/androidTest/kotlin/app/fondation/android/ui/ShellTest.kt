package app.fondation.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.material3.Text
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isFocused
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onLast
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeRight
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.test.swipeLeft
import androidx.compose.ui.test.withKeyDown
import androidx.test.espresso.Espresso
import app.fondation.android.data.SampleData
import app.fondation.android.data.SampleRequests
import app.fondation.android.data.SampleThreads
import app.fondation.android.data.SettingKeys
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.ThreadSlot
import app.fondation.android.ui.shell.PendingInsert
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.shell.Tab
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import uniffi.fondation_client_core.AppLink
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.EnvironmentView
import uniffi.fondation_client_core.TimelineCard
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind

/** The shell on the device the emulator plays: a phone, or a tablet with its columns. */
class ShellTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private val phone get() = Shots.device == "phone"
    private fun host(dark: Boolean? = null, extra: List<Area> = emptyList(), before: ShellHost.() -> Unit = {}) =
        ShellHost(extra = extra).apply { before(); show(compose, dark) }

    private fun text(s: String): SemanticsNodeInteraction = compose.onNodeWithText(s)
    private fun waitFor(s: String) = compose.waitUntil(5_000) { compose.onAllNodes(hasText(s, substring = true)).fetchSemanticsNodes().isNotEmpty() }

    // Phone

    @Test fun thePhoneStartsOnTheNewChatAndSlidesToTheList() {
        assumeTrue(phone)
        val h = host()
        compose.onNode(hasSetTextAction()).assertIsDisplayed()
        compose.onRoot().performTouchInput { swipeRight() }
        compose.waitUntil(5_000) { h.shell.state.value.listOpen }
        // The new chat beside it names its latest chats too.
        compose.onAllNodesWithText("Fix the flaky login test").onFirst().assertIsDisplayed()
        text("PR / Issues").assertIsDisplayed()
        Espresso.pressBack()
        compose.waitUntil(5_000) { !h.shell.state.value.listOpen }
        compose.onNodeWithContentDescription("Chats").performClick()
        compose.waitUntil(5_000) { h.shell.state.value.listOpen }
        // Not on a chat: a swipe there shows its buttons.
        compose.onNodeWithContentDescription("Health").performTouchInput { swipeLeft() }
        compose.waitUntil(5_000) { !h.shell.state.value.listOpen }
    }

    @Test fun aThreadOpensOverTheListAndBackReturnsToIt() {
        assumeTrue(phone)
        val h = host { shell.setListOpen(true) }
        compose.onAllNodesWithText("Fix the flaky login test").onFirst().performClick()
        waitFor("one time in five")
        compose.onNodeWithContentDescription("Thread actions").assertIsDisplayed()
        Espresso.pressBack()
        compose.waitForIdle()
        assertTrue(h.shell.state.value.listOpen)
        compose.onAllNodesWithText("Summary of the scheduler chapter").onFirst().assertIsDisplayed()
    }

    @Test fun theTabsKeepTheirStackAndBackGoesToChats() {
        assumeTrue(phone)
        val h = host { shell.setListOpen(true) }
        text("PR / Issues").performClick()
        compose.onAllNodesWithText("Pull requests").onFirst().assertIsDisplayed()
        text("Issues").performClick()
        compose.waitForIdle()
        assertEquals("issues", h.settings.text(SettingKeys.REVIEW_SECTION))
        Espresso.pressBack()
        compose.waitForIdle()
        assertEquals(Tab.Chats, h.shell.state.value.tab)
    }

    @Test fun settingsIsASheetWithPagesOnAPhone() {
        assumeTrue(phone)
        val h = host { shell.openSettings() }
        text("Search settings").assertIsDisplayed()
        compose.onNode(hasSetTextAction() and hasContentDescription("Search settings")).performTextInput("arch")
        // The list behind the sheet has a row of the same name.
        compose.onAllNodesWithText("Archived chats").onLast().performClick()
        waitFor("Could not load every archive")
        Espresso.pressBack()
        compose.waitForIdle()
        assertTrue(h.shell.state.value.settingsOpen)
        compose.onNodeWithContentDescription("Close").performClick()
        compose.waitForIdle()
        assertFalse(h.shell.state.value.settingsOpen)
    }

    @Test fun hiddenSectionsLeaveTheTabBar() {
        assumeTrue(phone)
        host { settings.set(SettingKeys.HIDDEN_TABS, "Chats,PRs,Issues,Usage") }
        text("All sections are hidden").assertIsDisplayed()
        text("Edit navigation tabs").performClick()
        compose.onAllNodesWithText("Navigation tabs").onFirst().assertIsDisplayed()
    }

    @Test fun theWorkPanelCoversThePhone() {
        assumeTrue(phone)
        host { shell.openThread("t1") }
        waitFor("one time in five")
        compose.onNodeWithContentDescription("Thread actions").performClick()
        text("Files").performClick()
        compose.onNodeWithContentDescription("Close panel").assertIsDisplayed()
        compose.onNodeWithContentDescription("Add panel surface").performClick()
        text("Preview").performClick()
        compose.waitForIdle()
        text("This screen is not built yet.").assertIsDisplayed()
        Espresso.pressBack()
        compose.waitForIdle()
        compose.onNodeWithContentDescription("Thread actions").assertIsDisplayed()
    }

    // Tablet

    @Test fun theTabletShowsTheListBesideTheDetail() {
        assumeTrue(!phone)
        val h = host()
        text("Fix the flaky login test").assertIsDisplayed()
        compose.onNode(hasSetTextAction()).assertIsDisplayed()
        text("Fix the flaky login test").performClick()
        waitFor("Yes, please.")
        compose.onAllNodesWithText("Fix the flaky login test").onFirst().assertIsSelected()
        assertEquals(Route.Thread("t1"), h.shell.state.value.selection)
        Espresso.pressBack()
        compose.waitForIdle()
        assertEquals(null, h.shell.state.value.selection)
    }

    @Test fun theInspectorDocksAtTheRight() {
        assumeTrue(!phone)
        host { shell.openThread("t1") }
        waitFor("Yes, please.")
        compose.onNodeWithContentDescription("Open files").performClick()
        compose.onNodeWithContentDescription("Close inspector").assertIsDisplayed()
        compose.onNodeWithContentDescription("Resize detail pane").assertIsDisplayed()
        compose.onNodeWithContentDescription("Maximize panel").performClick()
        compose.onNodeWithContentDescription("Restore panel").performClick()
        waitFor("Yes, please.")
        compose.onNodeWithContentDescription("Close inspector").performClick()
        compose.onNodeWithContentDescription("Open files").assertIsDisplayed()
    }

    @Test fun anotherThreadIsReadInTheInspector() {
        assumeTrue(!phone)
        val area = Area("test") {
            timelineRow("child", order = 1, matches = { it is TimelineCard.User && it.message.text.startsWith("Yes") }) { _, actions -> androidx.compose.material3.TextButton({ actions.openThread("t3") }) { Text("Open the child") } }
        }
        val h = host(extra = listOf(area)) { shell.openThread("t1") }
        waitFor("Open the child")
        text("Open the child").performClick()
        compose.onNodeWithContentDescription("Maximize thread").assertIsDisplayed()
        assertEquals("t1", h.shell.state.value.openThread)
        Shots.screen("reader-dark")
        compose.onNodeWithContentDescription("Maximize thread").performClick()
        compose.onNodeWithContentDescription("Close thread").performClick()
        compose.onNodeWithContentDescription("Maximize thread").assertIsDisplayed()
    }

    @Test fun settingsHasTwoColumnsAndItsSidebarHides() {
        assumeTrue(!phone)
        val h = host()
        text("Settings").performClick()
        text("Select a setting").assertIsDisplayed()
        text("General").performClick()
        text("This screen is not built yet.").assertIsDisplayed()
        compose.onNodeWithContentDescription(if (h.settings.bool(SettingKeys.SIDEBAR_VISIBLE) && wide()) "Maximize content" else "Hide sidebar").performClick()
        compose.waitForIdle()
        assertFalse(h.settings.bool(SettingKeys.SIDEBAR_VISIBLE))
        compose.onNodeWithContentDescription("Show sidebar").performClick()
    }

    private fun wide() = compose.activity.resources.configuration.screenWidthDp - 81 >= 1100

    // Both

    @Test fun sheetsCloseWithBack() {
        val h = host { shell.openInSheet(Route.GitOverview("t1")) }
        text("Git").assertIsDisplayed()
        Espresso.pressBack()
        compose.waitUntil(5_000) { h.shell.state.value.sheets.isEmpty() }
    }

    @Test fun thePaletteFindsRunsAndCloses() {
        val h = host { shell.setPalette(true) }
        compose.onNodeWithContentDescription("Search commands, projects, and threads").performTextInput("usage")
        // The rows of the empty field are still there for a moment.
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Ctrl+9").fetchSemanticsNodes().isEmpty() && compose.onAllNodesWithText("Ctrl+1").fetchSemanticsNodes().isNotEmpty() }
        compose.waitForIdle()
        // By its action, not by a touch: the keyboard may still be moving the row.
        compose.onNode(hasText("Ctrl+1") and hasClickAction()).performSemanticsAction(SemanticsActions.OnClick)
        compose.waitUntil(5_000) { h.shell.state.value.tab == Tab.Usage }
        assertFalse(h.shell.state.value.palette)
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun theKeyboardOpensDrivesAndClosesThePalette() {
        val h = host()
        fun keys(k: List<Key>, ctrl: Boolean = false) = compose.onAllNodes(isFocused()).onFirst().performKeyInput {
            if (ctrl) withKeyDown(Key.CtrlLeft) { k.forEach { pressKey(it) } } else k.forEach { pressKey(it) }
        }
        keys(listOf(Key.K), ctrl = true)
        compose.waitUntil(5_000) { h.shell.state.value.palette }
        keys(listOf(Key.Escape))
        compose.waitUntil(5_000) { !h.shell.state.value.palette }
        compose.runOnIdle { h.shell.setPalette(true) }
        waitFor("Ctrl+1")
        // Up from the first row goes to the last one, the oldest thread.
        keys(listOf(Key.DirectionUp))
        // Enter runs the row drawn as selected: on a slow machine it comes a frame after the arrow.
        compose.waitForIdle()
        Thread.sleep(500)
        compose.waitForIdle()
        keys(listOf(Key.Enter))
        compose.waitUntil(5_000) { h.shell.state.value.openThread == "t4" }
    }

    @Test fun aMachineTooOldSaysWhatToUpdate() {
        val old = EnvironmentView("e", "Studio", "studio", "macos", "arm64", true, 0u, 0u, "0.1.0", 0u, emptyList(), null, emptyList(), emptyList())
        ShellHost(SampleData.client().apply { shellValue = SampleData.shell.copy(environment = old) }).show(compose)
        text("Update Fondation on Studio").assertIsDisplayed()
        Shots.screen("too-old-dark")
    }

    @Test fun anUnknownRouteLeadsHome() {
        val h = host { shell.openFromOutside(Route.NotFound("fondation://x")) }
        text("Route not found").assertIsDisplayed()
        text("Return home").performClick()
        compose.waitForIdle()
        assertTrue(h.shell.state.value.chats.isEmpty())
    }

    @Test fun aPromptFromALinkWaitsInTheComposer() {
        val h = host()
        val link = AppLink.Prompt("Explain the scheduler", null, null)
        compose.runOnIdle { h.shell.openDraft(null, PendingInsert(null, null, link.prompt, "This prompt came from a link. Read it before you send.")) }
        waitFor("Explain the scheduler")
        waitFor("This prompt came from a link")
        assertTrue(h.client.createCalls.isEmpty())
    }

    @Test fun anAreaFillsItsSlotAndItsRow() {
        val area = Area("test") {
            threadSlot(ThreadSlot.AboveComposer, "queue") { Text("slot of ${threadId}") }
            timelineRow("special", order = 1, matches = { it is TimelineCard.User && it.message.text.startsWith("Yes") }) { entry, _ -> Text("special: ${entry.itemId}") }
        }
        host(extra = listOf(area)) { shell.openThread("t1") }
        waitFor("slot of t1")
        waitFor("special: i4")
    }

    @Test fun anApprovalIsAnsweredFromItsRow() {
        // A request is answered only while its run lives: this thread has one.
        val thread = SampleRequests.approval()
        val h = ShellHost(SampleThreads.client(thread))
        h.shell.openThread(thread.view.id)
        h.show(compose)
        waitFor("npm publish --tag next")
        text("Allow").performClick()
        // The card answers with a word of the core, by the command of the machine.
        compose.waitUntil(5_000) { h.client.requests.any { it.startsWith("POST /api/dispatch") } }
    }

    @Test fun aReplyIsReadWhileItIsWritten() {
        val h = host { shell.openThread("t3") }
        waitFor("one time in five")
        val words = "The build waits for the weekly cache to be made again on Monday morning".split(" ")
        fun reply(text: String, streaming: Boolean) {
            h.client.timelines["t3"] = SampleData.timeline.take(3) + TimelineItemView("live", 9u, TimelineKind.Assistant, text, streaming, false)
            h.observer.onEvent(ClientEvent.TimelineDelta("t3"))
        }
        for (n in 1..words.size step 3) {
            reply(words.take(n).joinToString(" "), streaming = true)
            waitFor(words.take(n).joinToString(" "))
        }
        reply(words.joinToString(" "), streaming = false)
        waitFor("Monday morning")
    }

    @Test fun aToastShowsOverASheet() {
        val h = host { shell.openInSheet(Route.GitOverview("t1")) }
        compose.runOnIdle { h.viewModel.toasts.failure("Couldn't push", "The branch moved.") }
        waitFor("Couldn't push")
        compose.onNodeWithContentDescription("Dismiss").performClick()
        compose.waitForIdle()
        assertEquals(null, h.viewModel.toasts.current)
    }

    @Test fun aFirstLaunchAsksToPair() {
        ShellHost(paired = false).show(compose)
        text("Pair with your computer").assertIsDisplayed()
    }

    // Pictures

    @Test fun picturesDark() = pictures(true)
    @Test fun picturesLight() = pictures(false)

    private fun pictures(dark: Boolean) {
        val look = if (dark) "dark" else "light"
        val h = host { settings.set(SettingKeys.COLOR_SCHEME, look) }
        fun shot(name: String, move: () -> Unit) {
            compose.runOnIdle(move)
            compose.waitForIdle()
            Thread.sleep(400)
            Shots.screen("$name-$look")
        }
        shot("home") {}
        shot("chats") { h.shell.setListOpen(true) }
        shot("thread") { h.shell.openThread("t1") }
        shot("palette") { h.shell.setPalette(true) }
        shot("choose-project") { h.shell.setPalette(false); h.shell.openFromOutside(Route.ChooseProject) }
        shot("moved") { h.shell.openFromOutside(Route.AddProjectMoved("t1")) }
        shot("not-found") { h.shell.openFromOutside(Route.NotFound("x")) }
        shot("pull-requests") { h.shell.select(Tab.PullRequests) }
        shot("settings") { h.shell.openSettings() }
        shot("settings-page") { h.shell.open(Route.SettingsPage("Environments"), app.fondation.android.ui.shell.StackId.Settings) }
        shot("sheet") { h.shell.closeSettings(); h.shell.openInSheet(Route.GuestShare("t1")) }
        shot("toast") { h.shell.closeSheet(); h.shell.openThread("t3"); h.viewModel.toasts.failure("Couldn't push", "The branch moved on the server.", null) }
        shot("no-sections") { h.shell.compose(); h.settings.set(SettingKeys.HIDDEN_TABS, "Chats,PRs,Issues,Usage") }
    }

    @Test fun pictureOfTheInspector() {
        assumeTrue(!phone)
        for (dark in listOf(true)) {
            host(dark) { shell.openThread("t1") }
            waitFor("Yes, please.")
            compose.onNodeWithContentDescription("Open files").performClick()
            compose.waitForIdle()
            Shots.screen("inspector-dark")
            compose.onNodeWithContentDescription("Toggle thread details panel").performClick()
            compose.waitForIdle()
            Shots.screen("inspector-details-dark")
        }
    }
}
