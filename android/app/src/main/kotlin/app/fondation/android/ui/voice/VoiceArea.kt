package app.fondation.android.ui.voice

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** Dictation and read-aloud (VOICE). */
val VoiceArea = Area("voice") {
    screen<Route.VoiceProvider> { Placeholder(stringResource(R.string.title_voice_provider), it) }
    screen<Route.SavedDictations> { Placeholder(stringResource(R.string.title_saved_dictations), it) }
    settingsPage(SettingsPageSpec("Voice", R.string.title_voice, Sym.Microphone) { Placeholder(stringResource(R.string.title_voice)) })
}
