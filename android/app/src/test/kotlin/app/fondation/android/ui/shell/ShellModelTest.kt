package app.fondation.android.ui.shell

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import uniffi.fondation_client_core.NavigationSection
import uniffi.fondation_client_core.navigationSections

class ShellModelTest {
    private var hidden = ""
    private var share = false
    private var lastProject: String? = "p1"
    private val reviewChoices = mutableListOf<Boolean>()

    private fun model(state: ShellState = ShellState()) = ShellModel(
        state, sections = { navigationSections(hidden) }, newChatProject = { lastProject }, shareWaits = { share }, selectReview = { reviewChoices += it },
    )

    private val ShellModel.now get() = state.value
    private fun thread(id: String) = Route.Thread(id)

    @Test fun theTabsFollowTheHiddenSections() {
        val m = model()
        assertEquals(listOf(Tab.Chats, Tab.PullRequests, Tab.Usage), m.visibleTabs())
        hidden = "PRs"
        assertEquals(listOf(Tab.Chats, Tab.PullRequests, Tab.Usage), m.visibleTabs())
        hidden = "PRs,Issues"
        assertEquals(listOf(Tab.Chats, Tab.Usage), m.visibleTabs())
        m.select(Tab.PullRequests)
        assertEquals(Tab.Chats, m.now.tab)
    }

    @Test fun aTabThatIsHiddenWhileShownGivesChats() {
        val m = model()
        m.select(Tab.Usage)
        hidden = "Usage"
        m.applySections()
        assertEquals(Tab.Chats, m.now.tab)
    }

    @Test fun settingsIsASheetOnAPhoneAndATabOnATablet() {
        val m = model()
        m.openSettings()
        assertTrue(m.now.settingsOpen)
        assertEquals(Tab.Chats, m.now.tab)
        // Unfolding the device keeps the user in Settings, folding it too.
        m.setTablet(true)
        assertEquals(Tab.Settings to false, m.now.tab to m.now.settingsOpen)
        assertTrue(Tab.Settings in m.visibleTabs())
        m.setTablet(false)
        assertEquals(Tab.Chats to true, m.now.tab to m.now.settingsOpen)
    }

    @Test fun aChatFromTheListStaysOverTheList() {
        val m = model()
        m.setListOpen(true)
        m.openThread("t1")
        assertEquals(listOf(Route.ChatsList, thread("t1")), m.now.chats)
        m.back(StackId.Chats)
        assertEquals(listOf<Route>(Route.ChatsList), m.now.chats)
        m.setListOpen(false)
        assertEquals(emptyList(), m.now.chats)
    }

    @Test fun thePagerCannotMoveUnderAThread() {
        val m = model()
        m.openThread("t1")
        m.setListOpen(true)
        assertEquals(listOf<Route>(thread("t1")), m.now.chats)
    }

    @Test fun aNotificationClosesWhatIsInFrontAndNeverStacksTheSamePage() {
        val m = model(ShellState(tab = Tab.Usage, settingsOpen = true, palette = true, sheets = listOf(listOf(Route.WhatsNew)), chats = listOf(thread("a"))))
        m.openFromOutside(thread("b"))
        assertEquals(ShellState(chats = listOf(thread("a"), thread("b"))), m.now)
        m.openFromOutside(thread("b"))
        assertEquals(listOf<Route>(thread("a"), thread("b")), m.now.chats)
    }

    @Test fun aLinkReplacesTheThreadTheAppReopenedByItself() {
        val m = model()
        m.opening(listOf(thread("last")), "p1")
        m.openFromOutside(thread("b"))
        assertEquals(listOf<Route>(thread("b")), m.now.chats)
    }

    @Test fun aLinkGoesOverTheListTheAppOpened() {
        val m = model()
        m.opening(listOf(Route.ChatsList), "p1")
        m.openFromOutside(Route.Health)
        assertEquals(listOf(Route.ChatsList, Route.Health), m.now.chats)
    }

    @Test fun newChatEmptiesTheStackAndAsksForTheKeyboard() {
        val m = model()
        m.setListOpen(true)
        m.openThread("t1")
        lastProject = "p2"
        val generation = m.now.homeGeneration
        m.compose()
        assertEquals(emptyList(), m.now.chats)
        assertTrue(m.now.focusHome)
        assertEquals("p2", m.now.homeProject)
        assertTrue(m.now.homeGeneration > generation)
        m.homeFocused()
        assertFalse(m.now.focusHome)
    }

    @Test fun aShareThatWaitsAsksForAProjectFirst() {
        val m = model()
        share = true
        m.compose()
        assertEquals(listOf<Route>(Route.ChooseProject), m.now.chats)
        // The tablet shows the choice in place of the new chat screen.
        m.setTablet(true)
        m.compose()
        assertEquals(emptyList(), m.now.chats)
    }

    @Test fun comingBackFromAChatOwesAFreshDraftButNotFromTheList() {
        val m = model()
        m.setListOpen(true)
        m.setListOpen(false)
        assertEquals(0, m.now.homeGeneration)
        m.openThread("t1")
        assertEquals(0, m.now.homeGeneration)
        lastProject = "p9"
        m.back(StackId.Chats)
        assertEquals(1 to "p9", m.now.homeGeneration to m.now.homeProject)
    }

    @Test fun theFirstMessageOpensTheThreadOverTheHomeOrInPlaceOfTheDraft() {
        val m = model()
        m.replaceTop("t1", firstMessage = true)
        assertEquals(listOf<Route>(thread("t1")), m.now.chats)
        // The user already left the draft: a late answer does not move them.
        m.replaceTop("t2", firstMessage = true)
        assertEquals(listOf<Route>(thread("t1")), m.now.chats)
        m.open(Route.Draft("p1"), StackId.Chats)
        m.replaceTop("t3", firstMessage = true)
        assertEquals(listOf<Route>(thread("t1"), thread("t3")), m.now.chats)
        // A fork replaces the thread.
        m.replaceTop("t4", firstMessage = false)
        assertEquals(listOf<Route>(thread("t1"), thread("t4")), m.now.chats)
        m.select(Tab.Usage)
        m.replaceTop("t5", firstMessage = true)
        assertEquals(listOf<Route>(thread("t1"), thread("t4")), m.now.chats)
    }

    @Test fun anUnknownThreadIsMarkedAndTheTabletGoesBackToItsHome() {
        val m = model()
        m.openThread("t1")
        m.threadNotFound("t1")
        assertEquals(listOf<Route>(thread("t1")) to setOf("t1"), m.now.chats to m.now.unavailable)
        m.setTablet(true)
        m.threadNotFound("t1")
        assertEquals("t1", m.now.lastUnavailable)
        assertNull(m.now.selection)
        m.openThread("t1")
        assertEquals(emptySet<String>() to null, m.now.unavailable to m.now.lastUnavailable)
    }

    @Test fun aWaitingTextIsGivenOnceToItsTarget() {
        val m = model()
        m.startThread("p1", null, "review this")
        assertEquals(listOf<Route>(Route.Draft("p1")), m.now.chats)
        assertNull(m.takeInsert(null, "p2"))
        assertNull(m.takeInsert("t1", null))
        assertEquals("review this", m.takeInsert(null, "p1")?.text)
        assertNull(m.takeInsert(null, "p1"))
        m.startThread("p1", "t1", "and this")
        assertEquals("and this", m.takeInsert("t1", null)?.text)
    }

    @Test fun aPullRequestOpensAloneOnItsTab() {
        val m = model()
        m.openThread("t1")
        m.showPullRequest("p1", 12)
        assertEquals(Tab.PullRequests, m.now.tab)
        assertEquals(listOf<Route>(Route.PullRequest("p1", 12)), m.now.pullRequests)
        assertEquals(listOf<Route>(thread("t1")), m.now.chats)
        assertEquals(listOf(false), reviewChoices)
    }

    @Test fun sheetsHoldTheirOwnStack() {
        val m = model()
        m.open(Route.GitOverview("t1"), StackId.Chats)
        assertEquals(emptyList(), m.now.chats)
        m.openInSheet(Route.Review("t1"))
        assertEquals(listOf(listOf(Route.GitOverview("t1"), Route.Review("t1"))), m.now.sheets)
        m.openInSheet(Route.GitCommit("t1"))
        assertEquals(2, m.now.sheets.size)
        m.closeSheet()
        m.backInSheet()
        assertEquals(listOf(listOf<Route>(Route.GitOverview("t1"))), m.now.sheets)
        m.backInSheet()
        assertEquals(emptyList(), m.now.sheets)
    }

    @Test fun aRowOfASidebarReplacesTheDetail() {
        val m = model()
        val sidebar = StackNavigator(m, StackId.Settings, columns = true)
        sidebar.openDetail(Route.SettingsPage("General"))
        sidebar.openDetail(Route.SettingsPage("Chat"))
        assertEquals(listOf<Route>(Route.SettingsPage("Chat")), m.now.settings)
        val phone = StackNavigator(m, StackId.Settings)
        phone.openDetail(Route.SettingsPage("Voice"))
        assertEquals(2, m.now.settings.size)
    }

    @Test fun theSamePageIsNotPushedTwice() {
        val m = model()
        repeat(2) { m.open(Route.Bots(), StackId.Chats) }
        assertEquals(listOf<Route>(Route.Bots()), m.now.chats)
    }

    @Test fun theOpenThreadIsKnownOnlyOnTheChatsTab() {
        val m = model()
        m.openThread("t1")
        assertEquals("t1", m.now.openThread)
        m.open(Route.Review("t1"), StackId.Chats)
        assertNull(m.now.openThread)
        m.back(StackId.Chats)
        m.select(Tab.Usage)
        assertNull(m.now.openThread)
    }

    @Test fun theStateSurvivesTheEndOfTheProcess() {
        val m = model()
        m.setListOpen(true)
        m.openThread("t1")
        m.open(Route.PullRequestAction("p", 3, PullRequestSheet.Review), StackId.Chats)
        val text = Json.encodeToString(m.now)
        assertEquals(m.now, Json.decodeFromString<ShellState>(text))
    }

    @Test fun phonesOnTheirSideKeepThePhoneLayout() {
        assertFalse(isTabletWindow(411, 891))
        assertFalse(isTabletWindow(891, 411))
        assertTrue(isTabletWindow(673, 841))
        assertTrue(isTabletWindow(1280, 800))
    }

    @Test fun everySectionHiddenLeavesChatsOnly() {
        hidden = NavigationSection.entries.joinToString(",") { mapOf("CHATS" to "Chats", "PULL_REQUESTS" to "PRs", "ISSUES" to "Issues", "USAGE" to "Usage").getValue(it.name) }
        assertEquals(listOf(Tab.Chats), model().visibleTabs())
    }
}
