package app.fondation.android.ui

import android.content.Intent
import android.net.Uri
import androidx.test.platform.app.InstrumentationRegistry
import app.fondation.android.MainActivity
import app.fondation.android.ui.shell.AppRequest
import app.fondation.android.ui.shell.AppShortcuts
import app.fondation.android.ui.shell.toRequest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.fondation_client_core.AppLink

/** What reaches the app from outside, read with the real intents of the system. */
class LinksTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private fun view(link: String) = Intent(Intent.ACTION_VIEW, Uri.parse(link))

    @Test fun theSystemOffersTheAppForItsLinksAndForShares() {
        val send = Intent(Intent.ACTION_SEND).setType("image/png")
        for (intent in listOf(view("fondation://thread/t1"), send, Intent(Intent.ACTION_SEND_MULTIPLE).setType("text/plain"))) {
            assertNotNull(intent.toString(), context.packageManager.resolveActivity(intent.setPackage(context.packageName), 0))
        }
    }

    @Test fun intentsBecomeRequests() {
        assertNull(Intent(Intent.ACTION_MAIN).toRequest())
        assertEquals(AppRequest.OpenThread("t1", "host"), Intent().putExtra(MainActivity.EXTRA_THREAD_ID_FCM, "t1").putExtra(MainActivity.EXTRA_HOST_ID, "host").toRequest())
        assertEquals(AppRequest.Link(AppLink.Thread("t1"), "fondation://thread/t1"), view("fondation://thread/t1").toRequest())
        assertEquals(AppRequest.Unknown("fondation://nope"), view("fondation://nope").toRequest())
        assertEquals("hello", (view("fondation://share?text=hello").toRequest() as AppRequest.Share).share.text)
        val file = Uri.parse("content://files/a.png")
        val shared = Intent(Intent.ACTION_SEND).setType("image/png").putExtra(Intent.EXTRA_STREAM, file).toRequest() as AppRequest.Share
        assertEquals(listOf(file) to "a.png", shared.share.files to shared.share.subtitle)
        assertNull(Intent(Intent.ACTION_SEND).setType("text/plain").toRequest())
    }

    @Test fun theMenuOfTheAppIconHoldsNewTaskAndTheLastThreads() {
        AppShortcuts(context).update(listOf("t1" to "Fix the login", "t2" to " "))
        val shortcuts = context.getSystemService(android.content.pm.ShortcutManager::class.java).dynamicShortcuts.sortedBy { it.rank }
        assertEquals(listOf("New task", "Fix the login", "Thread"), shortcuts.map { it.shortLabel })
        assertEquals("fondation://thread/t1", shortcuts[1].intent?.dataString)
    }
}
