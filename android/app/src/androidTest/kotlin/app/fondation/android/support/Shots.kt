package app.fondation.android.support

import android.graphics.Bitmap
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File

/** Screenshots of the tests: scripts/android/shots.sh brings them back. */
object Shots {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    /** `phone` or `tablet`, the first part of the name of each picture. */
    val device: String
        get() = context.resources.configuration.let { if (app.fondation.android.ui.shell.isTabletWindow(it.screenWidthDp, it.screenHeightDp)) "tablet" else "phone" }

    fun save(name: String, bitmap: Bitmap) {
        val folder = File(context.getExternalFilesDir(null), "shots").apply { mkdirs() }
        File(folder, "$name.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    /** The whole screen, with the sheets and dialogs over the app. */
    fun screen(name: String) {
        Thread.sleep(250)
        // The system gives none while it is busy: asked again.
        var picture: Bitmap? = null
        repeat(6) { if (picture == null) picture = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot() ?: run { Thread.sleep(500); null } }
        save("$device-$name", checkNotNull(picture) { "no screenshot" })
    }
}
