package app.fondation.android.ui.composer

import app.fondation.android.data.DaemonApi
import app.fondation.android.data.SettingsStore
import uniffi.fondation_client_core.recordRecentModel
import uniffi.fondation_client_core.syncRecentModels

/** The models used last, shared with the other apps of the machine. The phone keeps a copy. */
class RecentModels(private val api: DaemonApi, private val settings: SettingsStore) {
    suspend fun sync() {
        val answer = api.get(PATH).getOrNull() ?: return
        var write: String? = null
        settings.save("recent models") { write = syncRecentModels(settings.state, answer.status.toUShort(), answer.body) }
        write?.let { api.put(PATH, it) }
    }

    suspend fun record(key: String) {
        var write: String? = null
        settings.save("recent models") { write = recordRecentModel(settings.state, key) }
        write?.let { api.put(PATH, it) }
    }

    private companion object { const val PATH = "/api/kv/pref.models.recent" }
}
