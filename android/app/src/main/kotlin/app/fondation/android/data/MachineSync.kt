package app.fondation.android.data

import kotlinx.coroutines.flow.collectLatest
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.applyImportedPrefs
import uniffi.fondation_client_core.applyThemePayload

/**
 * What the phone takes from the machine each time the connection comes up: the theme its devices
 * share, and the preferences of an import, once per import (an undo puts the old values back).
 */
class MachineSync(private val repo: FondationRepository, private val api: DaemonApi, private val settings: SettingsStore) {
    suspend fun run() = repo.connection.collectLatest { if (it == ConnectionState.ONLINE) pull() }

    suspend fun pull() {
        read("settings.appTheme")?.let { theme -> settings.save("the shared theme") { applyThemePayload(settings.state, theme) } }
        // Android takes what the iPhone app takes: same screens, same keys.
        read("import.source.clientPrefs")?.let { prefs -> settings.save("the imported settings") { applyImportedPrefs(settings.state, prefs, "ios") } }
    }

    /** Null when the machine has no value, refuses this device or does not answer: nothing changes. */
    private suspend fun read(key: String): String? = api.get("/api/kv/$key").getOrNull()?.takeIf { it.ok }?.body
}
