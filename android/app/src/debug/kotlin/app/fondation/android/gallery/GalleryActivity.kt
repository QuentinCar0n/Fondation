package app.fondation.android.gallery

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import app.fondation.android.FondationApp
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.theme.FondationTheme

/** Every shared component in every state, in debug builds only. */
class GalleryActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val graph = (application as FondationApp).graph
        setContent {
            val settings by produceState<SettingsStore?>(null) { value = graph.settings.await() }
            settings?.let { FondationTheme(it) { Gallery() } }
        }
    }
}
