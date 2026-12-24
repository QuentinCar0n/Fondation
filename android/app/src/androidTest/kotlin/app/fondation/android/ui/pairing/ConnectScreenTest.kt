package app.fondation.android.ui.pairing

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onLast
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import app.fondation.android.data.AccountChange
import app.fondation.android.data.SampleAccount
import app.fondation.android.data.SampleData
import app.fondation.android.data.SettingKeys
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import app.fondation.android.ui.shell.Gate
import app.fondation.android.ui.shell.Route
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.Timeout
import uniffi.fondation_client_core.AccountException
import uniffi.fondation_client_core.AccountOverview
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.PairOutcome
import uniffi.fondation_client_core.PairedMachine

/** Account, pairing, computers and the state of the connection, over a fake core. */
class ConnectScreenTest {
    @get:Rule(order = 0) val limit: Timeout = Timeout(120, TimeUnit.SECONDS)
    @get:Rule(order = 1) val compose = createAndroidComposeRule<ComponentActivity>()

    private val client = SampleData.client().apply {
        paired.add(PairedMachine("e1", "http://studio")); paired.add(PairedMachine("e2", "http://192.0.2.8:7433"))
        requestImpl = { _, path, _ ->
            val body = when (path) {
                "/api/peers" -> """[{"environment_id":"e7","name":"Render farm","endpoint":"ws://127.0.0.1:9","status":"paired","linked_at_ms":1},{"environment_id":"e8","name":"Old Mini","endpoint":"ws://127.0.0.1:9","status":"expired","linked_at_ms":1}]"""
                "/api/host/app" -> """{"app_running":false,"keep_reachable":true,"can_relaunch":true}"""
                else -> null
            }
            JsonResponse(if (body == null) 404u else 200u, body, null, emptyList())
        }
    }

    private fun host(route: Route?, look: String = "dark", account: AccountOverview? = null, advanced: Boolean = false, paired: Boolean = true, before: ShellHost.() -> Unit = {}) = ShellHost(client, paired).apply {
        account?.let { a -> client.signedIn = true; client.overviewImpl = { a } }
        settings.set(SettingKeys.COLOR_SCHEME, look)
        if (advanced) settings.set(SettingKeys.UI_MODE, "advanced")
        if (paired) graph.repository.ensureStarted()
        before()
        show(compose)
        route?.let { compose.runOnIdle { shell.openFromOutside(it) } }
    }

    private fun waitFor(s: String, n: Int = 1) = compose.waitUntil(8_000) { compose.onAllNodes(hasText(s, substring = true)).fetchSemanticsNodes().size >= n }
    /** The one of the sheet in front: the composer of the new chat is behind it. */
    private fun field() = compose.onAllNodes(hasSetTextAction()).onLast()
    private fun called(part: String) = compose.waitUntil(5_000) { client.accountCalls.any { part in it } }

    @Test fun signInTakesEightDigitsThenShowsTheProfile() {
        host(Route.Account)
        waitFor("Sign in once to connect")
        compose.onNodeWithText("Continue with e-mail").assertIsNotEnabled()
        field().performTextInput("sam@example.com")
        compose.onNodeWithText("Continue with e-mail").performClick()
        waitFor("Code sent to sam@example.com")
        field().performTextInput("1234-567")
        compose.onNodeWithText("Sign in").assertIsNotEnabled()
        field().performTextInput("8")
        client.overviewImpl = { SampleAccount.overview() }
        compose.onNodeWithText("Sign in").performClick()
        waitFor("Sam Rivers")
        called("signin:")
    }

    @Test fun aPendingDeviceIsAllowedAndAMachineIsDeregisteredAfterAQuestion() {
        host(Route.Account, account = SampleAccount.overview())
        waitFor("Travel tablet")
        compose.onNodeWithText("Allow").performScrollTo().performClick()
        called("${AccountChange.ApproveDevice("d2", "4821-7730")}")
        compose.onNodeWithContentDescription("Actions for Build box").performScrollTo().performClick()
        compose.onNodeWithText("Deregister server").performClick()
        waitFor("Deregister server?")
        assertTrue(client.accountCalls.none { "Deregister" in it })
        compose.onNodeWithText("Deregister").performClick()
        called("${AccountChange.Deregister("h2")}")
        waitFor("a host space is now available")
    }

    @Test fun aRefusedChangeSaysWhy() {
        client.changeImpl = { throw AccountException.Refused(500u, "x", "The relay said no", "tr-9") }
        host(Route.Account, account = SampleAccount.overview(requests = listOf(SampleAccount.host("h5", "New Mini"))), advanced = true)
        waitFor("New Mini")
        compose.onNodeWithText("Add machine").performScrollTo().performClick()
        waitFor("Could not add machine")
        waitFor("Trace ID: tr-9")
    }

    @Test fun aMachineIsLinkedByItsCode() {
        client.linkImpl = { SampleAccount.host("h6", "Garage server", os = "linux", code = "WXYZ-1234") }
        host(Route.LinkMachine, account = SampleAccount.overview())
        waitFor("Find machine")
        compose.onNodeWithText("Find machine").assertIsNotEnabled()
        field().performTextInput("wxyz1234")
        compose.onNodeWithText("Find machine").performClick()
        waitFor("Link Garage server")
        compose.onNodeWithText("Link Garage server").performClick()
        called("${AccountChange.LinkMachine("WXYZ-1234")}")
    }

    @Test fun anotherComputerIsUsedAndOneIsForgotten() {
        val h = host(Route.Environments)
        client.onUse = { h.graph.secureStore.set("current_endpoint", it) }
        waitFor("192.0.2.8")
        compose.onNodeWithContentDescription("Expand details for 192.0.2.8").performClick()
        compose.onNodeWithContentDescription("Enable 192.0.2.8").performClick()
        compose.waitUntil(5_000) { h.graph.repository.chosen.value == "lan:http://192.0.2.8:7433" }
        assertTrue("http://192.0.2.8:7433" in client.attaches)
        compose.onAllNodes(hasContentDescription("Remove environment")).onFirst().performScrollTo().performClick()
        waitFor("Remove from this device?")
        compose.onNodeWithText("Remove environment").performClick()
        compose.waitUntil(5_000) { client.paired.map { it.endpoint } == listOf("http://studio") }
        // The other computer takes its place, the app stays open.
        compose.waitUntil(5_000) { h.graph.repository.chosen.value == "lan:http://studio" }
        assertEquals(Gate.Open, h.graph.gate.state.value)
    }

    @Test fun anAddressNeedsItsCode() {
        val h = host(Route.AddComputer())
        waitFor("Tap to scan")
        compose.onNodeWithContentDescription("Add computer").assertIsNotEnabled()
        compose.onNodeWithText("Address").performTextInput("192.0.2.9:7433")
        compose.onNodeWithContentDescription("Add computer").assertIsEnabled().performClick()
        waitFor("Enter the pairing code this machine shows.")
        assertTrue(client.codeCalls.isEmpty())
        compose.onNodeWithText("Code").performTextInput("tkt_1")
        compose.onNodeWithContentDescription("Add computer").performClick()
        compose.waitUntil(5_000) { client.codeCalls.singleOrNull()?.address == "http://192.0.2.9:7433" }
        compose.waitUntil(5_000) { h.shell.state.value.sheets.isEmpty() }
    }

    @Test fun aRemovedPhoneIsAskedToPairAgain() {
        val h = host(null)
        compose.waitUntil(5_000) { h.graph.machines.state.value.saved.size == 2 }
        h.observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.REVOKED))
        waitFor("Pair this device again")
        compose.onNodeWithText("Pair again").performClick()
        waitFor("Scan computer QR code")
        compose.onNodeWithText("Pair now").assertIsNotEnabled()
        compose.onNode(hasText("Or paste the pairing link") and hasSetTextAction()).performTextInput("fondation://pair?env=e&endpoint=http")
        compose.waitForIdle()
        compose.onNodeWithText("Pair now").performScrollTo().assertIsEnabled().performClick()
        waitFor("This pairing link is incomplete.")
    }

    @Test fun accountDark() = account("dark")
    @Test fun accountLight() = account("light")

    private fun shot(name: String, look: String) { compose.waitForIdle(); Thread.sleep(500); Shots.screen("connect-$name-$look") }

    private fun account(look: String) {
        val h = host(Route.Account, look, advanced = true)
        waitFor("Sign in once to connect")
        shot("sign-in", look)
        client.signedIn = true
        client.overviewImpl = { SampleAccount.overview(approved = false) }
        runCatching { h.graph.account.launch { handleLink("fondation://auth/none"); reload() } }
        compose.runOnIdle { h.graph.launch { account.sendCode("sam@example.com"); account.signInWithCode("12345678") } }
        waitFor("7730-4821")
        shot("waiting", look)
        client.overviewImpl = { SampleAccount.overview(requests = listOf(SampleAccount.host("h5", "New Mini"))) }
        waitFor("Set up Fondation Connect")
        shot("setup", look)
        compose.onNodeWithContentDescription("Close").performClick()
        waitFor("Sam Rivers")
        shot("profile", look)
        compose.onNodeWithText("Link a machine…").performScrollTo()
        shot("profile-end", look)
        compose.onNodeWithText("Link a machine…").performClick()
        waitFor("Find machine")
        shot("link", look)
    }

    @Test fun computersDark() = computers("dark")
    @Test fun computersLight() = computers("light")

    private fun computers(look: String) {
        val h = host(Route.Environments, look, SampleAccount.overview(), advanced = true)
        waitFor("Render farm")
        compose.waitUntil(8_000) { h.graph.machines.state.value.connected }
        compose.onNodeWithContentDescription("Expand details for Studio").performClick()
        shot("computers", look)
        compose.onNodeWithText("Render farm").performScrollTo()
        shot("computers-end", look)
        compose.runOnIdle { h.shell.openFromOutside(Route.EnvironmentPicker) }
        waitFor("Environment")
        shot("picker", look)
        compose.runOnIdle { h.shell.openFromOutside(Route.AddComputer("Render farm", "http://127.0.0.1:9")) }
        waitFor("Connect to Render farm")
        shot("add", look)
        compose.runOnIdle { h.shell.closeSheet(); h.shell.openFromOutside(Route.PairingIntro) }
        waitFor("Your phone works with your computer")
        shot("intro", look)
        client.pairImpl = { PairOutcome.PendingApproval("r", "4821") }
        client.resumeImpl = { PairOutcome.PendingApproval("r", "4821") }
        compose.onNodeWithText("Scan the code on your computer").performClick()
        waitFor("Scan computer QR code")
        shot("scan", look)
        compose.onNode(hasText("Or paste the pairing link") and hasSetTextAction()).performTextInput("fondation://pair?env=e&endpoint=http://192.0.2.7:7433&pk=k#secret=s")
        compose.waitForIdle()
        compose.onNodeWithText("Pair now").performScrollTo().assertIsEnabled().performClick()
        waitFor("Approve on your computer")
        shot("approve", look)
    }

    @Test fun awayDark() = away("dark")
    @Test fun awayLight() = away("light")

    private fun away(look: String) {
        val h = host(null, look, advanced = true)
        compose.waitUntil(8_000) { h.graph.presence.state.value.connected }
        h.observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.OFFLINE))
        compose.waitUntil(8_000) { compose.onAllNodes(hasContentDescription("Reconnecting to Studio")).fetchSemanticsNodes().isNotEmpty() }
        shot("chip", look)
        compose.runOnIdle { h.shell.setListOpen(true) }
        shot("chip-list", look)
        compose.waitUntil(25_000) { compose.onAllNodes(hasContentDescription("Studio is offline")).fetchSemanticsNodes().isNotEmpty() }
        compose.onAllNodes(hasContentDescription("Studio is offline")).onLast().performClick()
        shot("chip-offline", look)
        compose.runOnIdle { h.shell.openFromOutside(Route.Environments) }
        waitFor("did not answer")
        compose.onNodeWithContentDescription("Expand details for Studio").performClick()
        shot("diagnosis", look)
        compose.runOnIdle { h.shell.openFromOutside(Route.HostActions) }
        waitFor("is not answering. If the computer is awake")
        compose.onAllNodesWithText("Relaunch app").onLast().performClick()
        waitFor("Relaunch Fondation on Studio?")
        shot("relaunch", look)
    }
}
