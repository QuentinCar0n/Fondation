package app.fondation.android.e2e

import android.os.ParcelFileDescriptor
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.isEnabled
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.AndroidComposeTestRule
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.printToLog
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.test.ext.junit.rules.ActivityScenarioRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.fondation.android.BuildConfig
import app.fondation.android.MainActivity
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import androidx.compose.ui.test.hasTestTag
import app.fondation.android.FondationApp
import app.fondation.android.ui.attachments.ReadFiles
import app.fondation.android.ui.composer.DraftKey
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * End to end on an emulator against a real test `fondationd` (scripts/android/e2e.sh).
 *
 * Instrumentation argument `pairLink` (given by the script): a `fondation://pair?...` link whose
 * host is `10.0.2.2` (the emulator's host). The script approves the pairing request on the daemon
 * while the app waits.
 *
 * [connectSignInListsMachines] reads the account service URL and its test mailbox key from
 * [ACCOUNT_FILE] (0600, owned by the shell user, written by the script through adb's stdin), not
 * from the instrumentation arguments: the runner may log its argument bundle. The file is read
 * and deleted through the shell user (UiAutomation), and neither value is ever logged.
 *
 * [pairSendAndSeeLiveThenFinalReply] and [connectSignInListsMachines] expect a freshly installed
 * app (the script reinstalls it before each); [relaunchReattachesWithoutPairing] runs right after
 * the first one, on the same install, in a new process.
 */
@RunWith(AndroidJUnit4::class)
class FullTurnTest {
    @get:Rule
    val compose = createAndroidComposeRule<MainActivity>()

    private val args = InstrumentationRegistry.getArguments()

    @Test
    fun pairSendAndSeeLiveThenFinalReply() {
        val link = args.getString("pairLink")
        assertTrue("instrumentation argument pairLink is required", !link.isNullOrBlank())

        // Pairing by pasted link, then the daemon's approval (given by the script).
        compose.waitFor("pairing screen") { hasText("Or paste the pairing link") and hasSetTextAction() }
        compose.onNode(hasText("Or paste the pairing link") and hasSetTextAction()).performTextInput(link!!)
        compose.onNodeWithText("Pair").performClick()

        // Home: a first chat has no project, the one of the test daemon is chosen in the header.
        compose.waitFor("home", PAIRING_TIMEOUT_MS) { hasTestTag("fd.composer.field") }
        compose.waitFor("project button") { hasContentDescription("Project: No project") }
        compose.onNodeWithContentDescription("Project: No project").performClick()
        compose.waitFor("project in the menu") { hasText(PROJECT_NAME) }
        compose.onNodeWithText(PROJECT_NAME).performClick()
        compose.waitFor("project chosen") { hasContentDescription("Project: $PROJECT_NAME") }
        compose.onNode(hasTestTag("fd.composer.field")).performTextInput(PROMPT)
        compose.waitFor("send") { hasContentDescription("Send") and hasClickAction() and isEnabled() }
        compose.onNodeWithContentDescription("Send").performClick()

        // Thread: the reply streams in, then settles.
        compose.waitFor("own message in the thread") { hasText(PROMPT) }
        // Its first words show while the last ones are not written yet.
        compose.waitUntil(REPLY_TIMEOUT_MS) { shows(REPLY_START) && !shows(REPLY_END) }
        compose.waitFor("final reply", REPLY_TIMEOUT_MS) { hasText(REPLY_END, substring = true) }

        // Approval: the replay agent opens an approval card for a message holding "/approve" and
        // ends the turn with a fixed note once it is answered.
        compose.onNode(hasSetTextAction()).performTextInput(APPROVE_PROMPT)
        sendUntilAccepted { hasText("Allow") and hasClickAction() }
        compose.onNode(hasText("Allow") and hasClickAction()).performClick()
        compose.waitFor("approval answered", REPLY_TIMEOUT_MS) { hasText(APPROVED_NOTE) }
        compose.waitFor("card settled") { hasText("Allowed ·", substring = true) }

        // A file goes to the machine at once, then leaves with a message that names it.
        val drafts = (compose.activity.applicationContext as FondationApp).graph.drafts
        val draft = drafts.of(DraftKey(threadId()))
        draft.files.take { ReadFiles(listOf(drafts.intake.text(ATTACHED, "from the phone"))) }
        compose.waitFor("file on the machine", REPLY_TIMEOUT_MS) { hasContentDescription("Open $ATTACHED") }
        compose.onNode(hasTestTag("fd.composer.field")).performTextInput("Read this file")
        sendUntilAccepted { hasText("Read this file") and !hasTestTag("fd.composer.field") }
        compose.waitUntil(REPLY_TIMEOUT_MS) { draft.files.state.value.files.isEmpty() }
        compose.waitFor("file in the message", REPLY_TIMEOUT_MS) { hasText(ATTACHED, substring = true) }
    }

    private fun shows(text: String) = compose.onAllNodes(hasText(text, substring = true), useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()

    /** The thread on screen: the one the machine made for the first message. */
    private fun threadId(): String = (compose.activity.applicationContext as FondationApp).graph.repository.shell.value!!.activeThreads.first().id

    /**
     * Run after [pairSendAndSeeLiveThenFinalReply] in a new process, same install (the script
     * force-stops the app first): the app attaches again by itself, reopens the thread it was on
     * and lists it, without pairing again.
     */
    @Test
    fun relaunchReattachesWithoutPairing() {
        // The script killed the app on the thread: the thread comes back, whatever "Open on launch" says.
        compose.waitFor("last thread", PAIRING_TIMEOUT_MS) { hasTestTag("fd.composer.field") }
        assertTrue(
            "pairing screen shown after relaunch",
            compose.onAllNodes(hasText("Or paste the pairing link")).fetchSemanticsNodes().isEmpty(),
        )
        compose.waitFor("thread timeline from the machine", REPLY_TIMEOUT_MS) { hasText(APPROVED_NOTE) }
        // And the machine lists it.
        compose.onNodeWithContentDescription("Back").performClick()
        compose.waitFor("new chat screen") { hasContentDescription("Chats") and hasClickAction() }
        compose.onNodeWithContentDescription("Chats").performClick()
        compose.waitFor("thread list") { hasText(PROMPT) }
    }

    /**
     * Taps Send until the daemon takes the message: the run of the previous turn closes a moment
     * after its last item, and a message sent in between is refused as busy.
     */
    private fun sendUntilAccepted(accepted: () -> SemanticsMatcher) {
        val end = System.currentTimeMillis() + REPLY_TIMEOUT_MS
        while (true) {
            try {
                compose.waitFor("send button") { hasContentDescription("Send") and hasClickAction() and isEnabled() }
                compose.onNode(hasContentDescription("Send") and hasClickAction()).performClick()
                compose.waitFor("message accepted", 5_000L, accepted)
                return
            } catch (e: AssertionError) {
                if (System.currentTimeMillis() > end) throw e
            }
        }
    }

    @Test
    fun connectSignInListsMachines() {
        val lines = readAndDeleteAccountFile()
        val accountUrl = lines.getOrNull(0)?.trim()?.trimEnd('/')
        val mailKey = lines.getOrNull(1)?.trim()
        assumeTrue("no account service configured", !accountUrl.isNullOrBlank() && !mailKey.isNullOrBlank())
        // The app signs in on its built-in service: only run against that one (the key goes there).
        assumeTrue("account service is not the app's", accountUrl == BuildConfig.ACCOUNT_URL.trimEnd('/'))

        val email = "android-e2e-${UUID.randomUUID().toString().take(8)}@fondation-test.invalid"
        compose.waitFor("sign-in form") { hasText("Email") and hasSetTextAction() }
        compose.onNode(hasText("Email") and hasSetTextAction()).performTextInput(email)
        compose.onNodeWithText("Send a code").performClick()
        compose.waitFor("code sent", REPLY_TIMEOUT_MS) { hasText("We sent a code to", substring = true) }

        val code = mailboxCode(accountUrl!!, mailKey!!, email)
        compose.onNode(hasText("Code") and hasSetTextAction()).performTextInput(code)
        compose.onNodeWithText("Sign in").performClick()

        // The account's machines are listed; a new test account has none yet.
        compose.waitFor("machine list", REPLY_TIMEOUT_MS) { hasText("Choose a machine") }
        compose.waitFor("machine list content") { hasText("No machine is linked to this account yet.") }
    }

    /** Lines of [ACCOUNT_FILE] (empty when absent); the file is deleted in any case. */
    private fun readAndDeleteAccountFile(): List<String> {
        val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
        fun shell(cmd: String): String =
            ParcelFileDescriptor.AutoCloseInputStream(automation.executeShellCommand(cmd))
                .bufferedReader().use { it.readText() }
        return try {
            shell("cat $ACCOUNT_FILE").lines().filter { it.isNotBlank() }
        } finally {
            shell("rm -f $ACCOUNT_FILE")
        }
    }

    /** The sign-in code from the service's test mailbox (nothing is sent by mail). */
    private fun mailboxCode(base: String, key: String, email: String): String {
        val url = URL("$base/v1/test/mailbox?email=${URLEncoder.encode(email, "UTF-8")}")
        repeat(40) {
            Thread.sleep(500)
            val conn = url.openConnection() as HttpURLConnection
            try {
                conn.setRequestProperty("Authorization", "Bearer $key")
                conn.connectTimeout = 10_000
                conn.readTimeout = 10_000
                val status = conn.responseCode
                assertTrue("test mailbox answered $status", status == 200 || status == 404)
                if (status == 200) {
                    val text = JSONObject(conn.inputStream.bufferedReader().readText()).optString("text")
                    CODE.find(text)?.let { return it.groupValues[1] + it.groupValues[2] }
                }
            } finally {
                conn.disconnect()
            }
        }
        throw AssertionError("no sign-in code reached the test mailbox")
    }

    private fun AndroidComposeTestRule<ActivityScenarioRule<MainActivity>, MainActivity>.waitFor(
        what: String,
        timeoutMs: Long = STEP_TIMEOUT_MS,
        matcher: () -> SemanticsMatcher,
    ) {
        try {
            waitUntil(timeoutMs) {
                try {
                    onAllNodes(matcher(), useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() ||
                        onAllNodes(matcher()).fetchSemanticsNodes().isNotEmpty()
                } catch (e: IllegalStateException) {
                    false // no Compose hierarchy yet (activity starting or covered by a system dialog)
                }
            }
        } catch (e: Throwable) {
            // What was on screen, for the script's saved logcat (the tree holds no secret: the
            // account settings are never typed into the UI).
            runCatching { onRoot(useUnmergedTree = true).printToLog("FullTurnTest") }
            throw AssertionError("timed out waiting for $what", e)
        }
    }

    companion object {
        /** Same values as scripts/android/e2e.sh (project and replay fixture). */
        const val PROJECT_NAME = "android-e2e"
        private const val ATTACHED = "e2e.txt"
        const val PROMPT = "Réponds juste OK"
        const val REPLY_END = "rejoué en direct."
        const val REPLY_START = "OK. Ce"
        /** Replay agent trigger and its note once the card is approved (fondation-providers replay.rs). */
        const val APPROVE_PROMPT = "/approve"
        const val APPROVED_NOTE = "Commande approuvée et exécutée."

        /** Same path as scripts/android/e2e.sh: account URL on line 1, mail test key on line 2. */
        const val ACCOUNT_FILE = "/data/local/tmp/fondation-e2e-account"

        const val STEP_TIMEOUT_MS = 20_000L
        const val PAIRING_TIMEOUT_MS = 60_000L
        const val REPLY_TIMEOUT_MS = 30_000L

        private val CODE = Regex("(?<!\\d)(\\d{4}) ?(\\d{4})(?!\\d)")
    }
}
