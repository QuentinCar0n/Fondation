package app.fondation.android.push

import app.fondation.android.BuildConfig
import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import uniffi.fondation_client_core.PushPlatform

/**
 * Push needs two registrations, and a Fondation Connect session for both:
 * 1. the FCM token with the account service (`registerPushToken`), once per (token, account
 *    device) pair. The pair is persisted, and forgotten on sign-out and on final connection
 *    states, since the service clears the token on logout;
 * 2. this phone with the attached machine (daemon client KV `notifications.devices.<install id>`,
 *    the same entry the iPhone app writes): the daemon reads it to decide whom to push. Written
 *    after a token registration and on each connection, when its body changed.
 *
 * A device paired on the local network only, without a Connect session, gets no push.
 */
class PushRegistrar(
    private val repo: FondationRepository,
    private val tokenSource: suspend () -> String?,
    private val notificationsEnabled: () -> Boolean = { true },
    private val enabled: Boolean = BuildConfig.PUSH_ENABLED,
    private val log: (String) -> Unit = {},
) {
    private val lock = Mutex()

    /** "machine|body" of the last registration written to a machine in this process. */
    private var lastMachineRegistration: String? = null
    private var tokenFailureLogged = false

    /** Called when the connection to the machine is online. */
    suspend fun onConnected() {
        if (!enabled || !repo.isSignedInAsync()) return
        val token = try {
            tokenSource()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            log("push_token_unavailable: ${e.javaClass.simpleName}")
            null
        }
        registerWithMachine(token != null && registerToken(token))
    }

    /** Called when Firebase rotates the token. */
    suspend fun onNewToken(token: String) {
        if (!enabled || !repo.isSignedInAsync()) return
        registerWithMachine(registerToken(token))
    }

    /** True when the token is registered with the account service for this account device. */
    private suspend fun registerToken(token: String): Boolean = lock.withLock {
        val device = repo.accountDeviceId() ?: return false
        val pair = "$token|$device"
        if (repo.lastPushRegistration() == pair) return true
        // On failure the pair is not saved, so the next connection retries.
        val result = repo.registerPushToken(PushPlatform.FCM, token, false)
        result.onSuccess {
            repo.savePushRegistration(pair)
            tokenFailureLogged = false
        }.onFailure {
            if (!tokenFailureLogged) log("push token registration failed: ${it.javaClass.simpleName}: ${it.message}")
            tokenFailureLogged = true
        }
        result.isSuccess
    }

    private suspend fun registerWithMachine(pushRegistered: Boolean) {
        lock.withLock {
            val machine = repo.currentMachine() ?: return
            val device = repo.accountDeviceId() ?: return
            val body = phoneRegistration(pushRegistered && notificationsEnabled(), device)
            val mark = "$machine|$body"
            if (lastMachineRegistration == mark) return
            repo.putKv(REGISTRATION_PREFIX + repo.installId(), body)
                .onSuccess { lastMachineRegistration = mark }
                .onFailure { log("machine push registration failed: ${it.javaClass.simpleName}: ${it.message}") }
        }
    }

    companion object {
        /** The daemon's prefix (`mobile_push.rs` `REGISTRATION_PREFIX`). */
        const val REGISTRATION_PREFIX = "notifications.devices."

        /**
         * The phone registration the daemon reads (`PhoneRegistration`, camelCase keys): approvals
         * and questions only, no thread titles in pushes.
         */
        fun phoneRegistration(push: Boolean, accountDeviceId: String): String =
            """{"accountDeviceId":${jsonString(accountDeviceId)},"onlyWhenNeeded":true,""" +
                """"platform":"android","push":$push,"pushTitles":false}"""

        private fun jsonString(s: String): String = buildString {
            append('"')
            for (c in s) {
                when {
                    c == '"' -> append("\\\"")
                    c == '\\' -> append("\\\\")
                    c < ' ' -> append("\\u%04x".format(c.code))
                    else -> append(c)
                }
            }
            append('"')
        }
    }
}
