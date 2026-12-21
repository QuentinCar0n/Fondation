package app.fondation.android.push

import app.fondation.android.BuildConfig
import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import uniffi.fondation_client_core.PushPlatform

/**
 * Registers the FCM token with the daemon once per (token, machine) pair. The last registered
 * pair is persisted, so a restart does not register again.
 */
class PushRegistrar(
    private val repo: FondationRepository,
    private val tokenSource: suspend () -> String?,
    private val enabled: Boolean = BuildConfig.PUSH_ENABLED,
) {
    private val lock = Mutex()

    /** Called when the connection to the machine is online. */
    suspend fun onConnected() {
        if (!enabled) return
        val token = try { tokenSource() } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (e: Exception) { null }
        if (token != null) register(token)
    }

    /** Called when Firebase rotates the token. */
    suspend fun onNewToken(token: String) {
        if (!enabled) return
        register(token)
    }

    private suspend fun register(token: String) = lock.withLock {
        val machine = repo.currentMachine() ?: return
        val pair = "$token|$machine"
        if (repo.lastPushRegistration() == pair) return
        // On failure the pair is not saved, so the next connection retries.
        if (repo.registerPushToken(PushPlatform.FCM, token, false).isSuccess) repo.savePushRegistration(pair)
    }
}
