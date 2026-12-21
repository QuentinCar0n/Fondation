package app.fondation.android

import android.content.Context
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.KeystoreSecureStore
import app.fondation.android.data.UniffiCoreClient
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import app.fondation.android.ui.chats.ChatsViewModel
import app.fondation.android.ui.home.HomeViewModel
import app.fondation.android.ui.machine.MachineViewModel
import app.fondation.android.ui.pairing.PairingViewModel
import app.fondation.android.ui.thread.ThreadViewModel
import androidx.lifecycle.createSavedStateHandle
import app.fondation.android.push.PushRegistrar
import com.google.firebase.messaging.FirebaseMessaging
import java.io.File
import kotlin.coroutines.resume
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import uniffi.fondation_client_core.ConnectionState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import uniffi.fondation_client_core.FondationClient
import uniffi.fondation_client_core.LogLevel
import uniffi.fondation_client_core.Logger

/** Hand-wired dependencies, created once in [FondationApp.onCreate]. */
class AppGraph(context: Context) {
    val appContext: Context = context.applicationContext
    val secureStore: KeystoreSecureStore = KeystoreSecureStore(appContext)

    private val scope = CoroutineScope(SupervisorJob())

    /** The core client is created on first use, off the main thread, in `filesDir/fondation`. */
    fun pairingViewModelFactory(): ViewModelProvider.Factory = viewModelFactory {
        initializer { PairingViewModel(repository, BuildConfig.ACCOUNT_URL) }
    }

    fun homeViewModelFactory(): ViewModelProvider.Factory = viewModelFactory {
        initializer { HomeViewModel(repository) }
    }

    fun chatsViewModelFactory(): ViewModelProvider.Factory = viewModelFactory {
        initializer { ChatsViewModel(repository) }
    }

    fun machineViewModelFactory(): ViewModelProvider.Factory = viewModelFactory {
        initializer { MachineViewModel(repository) }
    }

    fun threadViewModelFactory(): ViewModelProvider.Factory = viewModelFactory {
        initializer { ThreadViewModel(repository, createSavedStateHandle()) }
    }

    /**
     * Registers the FCM token with the account service, and this phone with the attached machine,
     * each time the connection comes online (needs a Fondation Connect session).
     */
    val pushRegistrar: PushRegistrar by lazy {
        PushRegistrar(
            repository,
            ::fcmToken,
            notificationsEnabled = { NotificationManagerCompat.from(appContext).areNotificationsEnabled() },
            log = { Log.w("fondation-push", it) },
        )
    }

    val repository: FondationRepository = FondationRepository(
        clientFactory = { observer ->
            val dir = File(appContext.filesDir, "fondation").apply { mkdirs() }
            UniffiCoreClient(FondationClient(dir.absolutePath, secureStore, observer, AndroidLogger))
        },
        scope = scope,
        secureStore = secureStore,
        log = { Log.w("fondation-core", it) },
    )

    init {
        if (BuildConfig.PUSH_ENABLED) {
            scope.launch {
                repository.connection.collect {
                    if (it == ConnectionState.ONLINE) {
                        try {
                            pushRegistrar.onConnected()
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            Log.w("fondation-push", "push registration failed", e)
                        }
                    }
                }
            }
        }
    }
}

private object AndroidLogger : Logger {
    private const val TAG = "fondation-core"
    override fun log(level: LogLevel, message: String) {
        when (level) {
            LogLevel.DEBUG -> Log.d(TAG, message)
            LogLevel.INFO -> Log.i(TAG, message)
            LogLevel.WARN -> Log.w(TAG, message)
            LogLevel.ERROR -> Log.e(TAG, message)
        }
    }
}

/** Current FCM token, or null when Firebase cannot provide one. Only call when push is enabled. */
private suspend fun fcmToken(): String? = suspendCancellableCoroutine { cont ->
    FirebaseMessaging.getInstance().token.addOnCompleteListener { task ->
        cont.resume(if (task.isSuccessful) task.result else null)
    }
}
