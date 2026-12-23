package app.fondation.android

import android.content.Context
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import app.fondation.android.data.CoreClient
import app.fondation.android.data.CoreDaemonApi
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.KeystoreSecureStore
import app.fondation.android.data.MachineSync
import app.fondation.android.data.MessageQueue
import app.fondation.android.data.SettingsStore
import app.fondation.android.data.MediaLoader
import app.fondation.android.data.ReadAloud
import app.fondation.android.data.UniffiCoreClient
import app.fondation.android.push.ApprovalAnswerJob
import app.fondation.android.push.ApprovalAnswering
import app.fondation.android.push.ApprovalNotifications
import app.fondation.android.push.PushRegistrar
import app.fondation.android.ui.composer.DraftStore
import app.fondation.android.ui.composer.MachineCatalog
import app.fondation.android.ui.shell.AppShortcuts
import app.fondation.android.ui.thread.list.ScrollMemory
import app.fondation.android.ui.shell.MachineGate
import app.fondation.android.ui.shell.ShareInbox
import com.google.firebase.messaging.FirebaseMessaging
import java.io.File
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.DeviceState
import uniffi.fondation_client_core.FondationClient
import uniffi.fondation_client_core.LogLevel
import uniffi.fondation_client_core.Logger
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.migrateMobilePrefs

/**
 * Hand-wired dependencies, created once in [FondationApp.onCreate]. A test on a device gives its
 * own folder, store and core client.
 */
class AppGraph(
    context: Context,
    private val folder: String = "fondation",
    val secureStore: SecureStore = KeystoreSecureStore(context.applicationContext),
    client: ((ClientObserver) -> CoreClient)? = null,
) {
    val appContext: Context = context.applicationContext

    private val scope = CoroutineScope(SupervisorJob())
    private val dataDir by lazy { File(appContext.filesDir, folder).apply { mkdirs() } }

    /**
     * Settings of this phone. Opened off the main thread at launch (native library and a small
     * database); the activity waits for it before its first frame.
     */
    val settings: Deferred<SettingsStore> = scope.async(Dispatchers.IO) {
        val state = DeviceState.open(dataDir.absolutePath)
        migrateMobilePrefs(state)
        SettingsStore(state) { Log.w("fondation-settings", it) }
    }

    val repository: FondationRepository = FondationRepository(
        clientFactory = client ?: { observer -> UniffiCoreClient(FondationClient(dataDir.absolutePath, secureStore, observer, AndroidLogger)) },
        scope = scope,
        secureStore = secureStore,
        log = { Log.w("fondation-core", it) },
    )

    /** Routes of the daemon the typed client does not have. */
    val daemon: DaemonApi = CoreDaemonApi(repository)

    /** Pictures and files of the messages, with their copies on the phone. */
    val media by lazy { MediaLoader(repository, File(appContext.cacheDir, "$folder-media")) }

    /** The voice that reads replies aloud. */
    val reader by lazy { ReadAloud(appContext) }

    private var places: ScrollMemory? = null

    /** Where the reader was in each thread. The first call of a run looks at how the last one ended. */
    @Synchronized
    fun scrollMemory(settings: SettingsStore): ScrollMemory =
        places ?: ScrollMemory(settings, scope).also { places = it; if (ScrollMemory.wasInterrupted(appContext)) it.afterInterruption() }

    val gate = MachineGate(repository, scope)

    /** The unsent messages, the messages that wait, and what the machine offers to write one. */
    val drafts by lazy { DraftStore(repository, scope, settings::await, appContext) }
    val outbox by lazy { MessageQueue(repository, { settings.await().state }, scope) }
    val machineCatalog by lazy { MachineCatalog(daemon) }

    val approvalNotifications by lazy { ApprovalNotifications(appContext) }
    val approvalAnswering by lazy { ApprovalAnswering(repository, { settings.await().state }, scope, { approvalNotifications.result(it) }) { ApprovalAnswerJob.schedule(appContext, it) } }

    /** What the user shared with the app and has not put in a chat yet. */
    val share = ShareInbox()

    val shortcuts = AppShortcuts(appContext)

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

    init {
        outbox.start()
        approvalAnswering.start()
        scope.launch { MachineSync(repository, daemon, settings.await()).run() }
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
