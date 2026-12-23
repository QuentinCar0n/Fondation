package app.fondation.android.gallery

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.wrapContentHeight
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.DeviceConfigurationOverride
import androidx.compose.ui.test.FontScale
import androidx.compose.ui.test.ForcedSize
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.then
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import app.fondation.android.ui.theme.FondationTheme
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test

/** Every shared component, light and dark, and at the largest text size. */
class GalleryShots {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun everySectionInEveryAppearance() {
        assumeTrue("the gallery is drawn once, on the phone", Shots.device == "phone")
        val settings = ShellHost().settings
        var shown by mutableStateOf(Triple(gallerySections.first(), true, 1f))
        compose.setContent {
            val (section, dark, font) = shown
            // Tall enough for a whole section: the window is scaled to fit.
            DeviceConfigurationOverride(DeviceConfigurationOverride.ForcedSize(DpSize(411.dp, 1300.dp * font)) then DeviceConfigurationOverride.FontScale(font)) {
                FondationTheme(settings, dark) {
                    key(section.first, dark, font) {
                        Box(Modifier.fillMaxWidth().wrapContentHeight(Alignment.Top).testTag("section")) { GallerySection(section.first, section.second) }
                    }
                }
            }
        }
        for (section in gallerySections) for ((dark, font) in listOf(true to 1f, false to 1f, true to 2f)) {
            compose.mainClock.autoAdvance = false
            shown = Triple(section, dark, font)
            compose.mainClock.advanceTimeBy(1_500)
            val name = listOf("gallery", section.first, if (dark) "dark" else "light").joinToString("-") + if (font > 1f) "-font200" else ""
            Shots.save(name, compose.onNodeWithTag("section").captureToImage().asAndroidBitmap())
        }
    }
}
