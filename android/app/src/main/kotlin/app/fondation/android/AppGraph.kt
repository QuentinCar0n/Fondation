package app.fondation.android

import android.content.Context
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import app.fondation.android.data.AccountRepository
import app.fondation.android.data.AccountVault
import app.fondation.android.data.CoreClient
import app.fondation.android.data.CoreDaemonApi
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.HostControl
import app.fondation.android.data.KeystoreSecureStore
import app.fondation.android.data.MachineBook
import app.fondation.android.data.MachineSync
import app.fondation.android.data.MessageQueue
import app.fondation.android.data.Presence
import app.fondation.android.data.SavedMachine
import app.fondation.android.data.SettingsStore
import app.fondation.android.data.MediaLoader
import app.fondation.android.data.ReadAloud
import app.fondation.android.data.TaskQueue
import app.fondation.android.data.UniffiCoreClient
import app.fondation.android.push.ApprovalAnswerJob
import app.fondation.android.push.ApprovalAnswering
import app.fondation.android.push.ApprovalNotifications
import app.fondation.android.push.PushRegistrar
import app.fondation.android.ui.composer.DraftKey
import app.fondation.android.ui.composer.DraftStore
import app.fondation.android.ui.composer.MachineCatalog
import app.fondation.android.data.networkPath
import app.fondation.android.ui.chats.Triage
import app.fondation.android.ui.home.NewChatPlace
import app.fondation.android.ui.projects.AppAccessSuggestion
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
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.DeviceState
import uniffi.fondation_client_core.FondationClient
import uniffi.fondation_client_core.LogLevel
import uniffi.fondation_client_core.Logger
import uniffi.fondation_client_core.MessageSendOutcome
import uniffi.fondation_client_core.OutgoingTurn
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

    val gate = MachineGate(repository, scope) { machines.state.value.saved.size > 1 }

    /** The Fondation account of this phone, for every screen that shows it. */
    val account = AccountRepository(repository, settings, scope, BuildConfig.ACCOUNT_URL, File(appContext.cacheDir, "account-avatars-$folder"), secureStore as? AccountVault)

    /** The computers this phone knows, and the one it works with. */
    val machines = MachineBook(repository, settings, scope)

    /** The connection as every screen says it. */
    val presence = Presence(
        repository, machines.state, networkPath(appContext),
        if (appContext.resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "phone", scope,
    )

    /** The app and the service of the machine in use. */
    val host = HostControl(repository, daemon, scope)

    /** New chats that wait for the machine, and unsent drafts. */
    val tasks = TaskQueue(repository, settings, scope, ::deliver)

    /** The first message of a chat that was just made. Refused: its text goes back in the composer of the chat, with the reason said. */
    suspend fun deliver(turn: OutgoingTurn) {
        val sent = outbox.send(turn, null)
        if (sent.outcome != MessageSendOutcome.REFUSE) return
        drafts.of(DraftKey(turn.threadId)).giveBack(turn.text, turn.attachments)
        repository.tell(listOfNotNull(appContext.getString(R.string.message_not_sent), sent.result.failure).joinToString(". "))
    }

    val triage = Triage(repository, daemon)

    /** Where the next new chat starts. */
    val newChat = NewChatPlace(repository, daemon)

    /** Work that goes on when the screen that started it is left. */
    fun launch(block: suspend AppGraph.() -> Unit) { scope.launch { block() } }

    /** Works with another saved computer. False: the phone has to be paired there first. */
    suspend fun useMachine(machine: SavedMachine): Boolean = machines.use(machine).also { if (it) gate.paired() }

    /** Machines of the account the user removed from this phone: they do not open by themselves again. */
    val removedHosts = mutableSetOf<String>()

    /** A machine of the account, through Fondation Connect. */
    suspend fun useHost(id: String, name: String) {
        removedHosts -= id
        val url = FondationRepository.CONNECT_PREFIX + id
        machines.add(url, name)
        if (repository.chosen.value == url) repository.retryNow() else repository.use(url)
        gate.paired()
    }

    /** Forgets a computer. When it was the one in use, the next saved one takes its place, else the welcome. */
    suspend fun removeMachine(machine: SavedMachine) {
        val current = machines.state.value.isCurrent(machine)
        machine.hostId?.let(removedHosts::add)
        machines.remove(machine)
        if (current && machines.state.value.saved.none { useMachine(it) }) gate.leave()
    }

    /** The unsent messages, the messages that wait, and what the machine offers to write one. */
    val drafts by lazy { DraftStore(repository, scope, settings::await, appContext) }
    val outbox by lazy { MessageQueue(repository, { settings.await().state }, scope) }
    val machineCatalog by lazy { MachineCatalog(daemon) }

    val approvalNotifications by lazy { ApprovalNotifications(appContext) }
    val approvalAnswering by lazy { ApprovalAnswering(repository, { settings.await().state }, scope, { approvalNotifications.result(it) }) { ApprovalAnswerJob.schedule(appContext, it) } }

    /** What the user shared with the app and has not put in a chat yet. */
    val share = ShareInbox()

    val shortcuts = AppShortcuts(appContext)

    /** After a clone: the GitHub app of the machine does not reach its owner. Shown over the app, once. */
    val appAccess = MutableStateFlow<AppAccessSuggestion?>(null)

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
        tasks.start()
        scope.launch { ConnectFollower(this@AppGraph).run() }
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
