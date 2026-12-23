package app.fondation.android

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.appAreas
import app.fondation.android.ui.shell.AppRequest
import app.fondation.android.ui.shell.AppRoot
import app.fondation.android.ui.shell.ShellViewModel
import app.fondation.android.ui.shell.toRequest
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FondationTheme

class MainActivity : ComponentActivity() {
    /** What the last intent asks for, until the shell has done it. */
    private val request = mutableStateOf<AppRequest?>(null)
    private var shell: ShellViewModel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        if (savedInstanceState == null) request.value = intent?.toRequest()
        val graph = (application as FondationApp).graph
        setContent {
            // Black until the settings are read, as the dark default: no flash of another theme.
            val settings by produceState<SettingsStore?>(null) { value = graph.settings.await() }
            val store = settings
            if (store == null) {
                Box(Modifier.fillMaxSize().background(Color.Black))
            } else {
                FondationTheme(store) {
                    val dark = Fondation.colors.dark
                    LaunchedEffect(dark) {
                        val style = if (dark) SystemBarStyle.dark(android.graphics.Color.TRANSPARENT)
                        else SystemBarStyle.light(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT)
                        enableEdgeToEdge(style, style)
                    }
                    val vm: ShellViewModel = viewModel(
                        factory = viewModelFactory {
                            initializer { ShellViewModel(graph.repository, store, graph.share, createSavedStateHandle(), graph.shortcuts::update) }
                        },
                    )
                    shell = vm
                    val areas = remember { appAreas() }
                    AppRoot(vm, graph, store, areas, request.value, onRequestDone = { request.value = null })
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        intent.toRequest()?.let { request.value = it }
    }

    override fun onStart() {
        super.onStart()
        shell?.toForeground()
    }

    override fun onStop() {
        super.onStop()
        // A rotation is not a trip to the background.
        if (!isChangingConfigurations) shell?.toBackground()
    }

    companion object {
        const val EXTRA_THREAD_ID = "threadId"
        const val EXTRA_THREAD_ID_FCM = "thread_id"
        /** Account host id of the machine that sent the push (same key in both intents). */
        const val EXTRA_HOST_ID = "host_id"
    }
}
