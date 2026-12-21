package app.fondation.android.data

import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.PushPlatform
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.TimelineItemView

/**
 * Single access point to the core. The client is created lazily, once, off the main thread
 * (the core refuses two clients on one data directory). Core events only update state; every
 * re-read of the client happens in [scope] on [Dispatchers.IO], never on the callback thread.
 */
class FondationRepository(
    private val clientFactory: (ClientObserver) -> CoreClient,
    private val scope: CoroutineScope,
    private val secureStore: SecureStore,
    private val log: (String) -> Unit = {},
) {
    private val _connection = MutableStateFlow(ConnectionState.OFFLINE)
    val connection: StateFlow<ConnectionState> = _connection.asStateFlow()

    private val _shell = MutableStateFlow<ShellView?>(null)
    val shell: StateFlow<ShellView?> = _shell.asStateFlow()

    private val _approvals = MutableSharedFlow<Pair<String, String>>(extraBufferCapacity = 64)
    val approvals: SharedFlow<Pair<String, String>> = _approvals.asSharedFlow()

    private val _notices = MutableSharedFlow<String>(extraBufferCapacity = 64)
    val notices: SharedFlow<String> = _notices.asSharedFlow()

    private val timelines = ConcurrentHashMap<String, MutableStateFlow<List<TimelineItemView>>>()

    private val clientLock = Mutex()
    @Volatile private var client: CoreClient? = null

    // One conflated trigger and one consumer per flow: reads of the same flow never overlap, so the
    // last write always comes from the latest read, and bursts of events coalesce into one re-read.
    private val shellTrigger = Channel<Unit>(Channel.CONFLATED)
    private val timelineTriggers = ConcurrentHashMap<String, Channel<Unit>>()

    init {
        scope.launch(Dispatchers.IO) { for (u in shellTrigger) readShell() }
    }

    private val observer = object : ClientObserver {
        override fun onEvent(event: ClientEvent) {
            when (event) {
                is ClientEvent.ConnectionStateChanged -> _connection.value = event.state
                ClientEvent.ShellChanged -> shellTrigger.trySend(Unit)
                is ClientEvent.TimelineDelta -> {
                    timelineTriggers[event.threadId]?.trySend(Unit)
                }
                is ClientEvent.ApprovalRequested -> _approvals.tryEmit(event.threadId to event.requestId)
                is ClientEvent.NoticePosted -> _notices.tryEmit(event.message)
            }
        }
    }

    private suspend fun client(): CoreClient {
        client?.let { return it }
        return clientLock.withLock {
            client ?: withContext(Dispatchers.IO) {
                clientFactory(observer).also {
                    client = it
                    _connection.value = it.connectionState()
                    _shell.value = it.shell()
                }
            }
        }
    }

    private suspend fun readShell() {
        try {
            _shell.value = client().shell()
        } catch (e: Throwable) {
            reportReadFailure("shell", e)
        }
    }

    private suspend fun readTimeline(threadId: String) {
        val flow = timelines[threadId] ?: return
        try {
            flow.value = client().timeline(threadId)
        } catch (e: Throwable) {
            reportReadFailure("timeline", e)
        }
    }

    /** Keeps the last good value; the failure is logged and surfaced as a notice. */
    private fun reportReadFailure(what: String, e: Throwable) {
        e.rethrowIfCancelled()
        log("re-read of $what failed: ${e.javaClass.simpleName}")
        _notices.tryEmit("Could not refresh $what")
    }

    /** One flow per thread, filled on first use and refreshed on every delta of that thread. */
    fun timeline(threadId: String): StateFlow<List<TimelineItemView>> {
        var created = false
        val flow = timelines.computeIfAbsent(threadId) {
            created = true
            MutableStateFlow(emptyList())
        }
        if (created) {
            val trigger = Channel<Unit>(Channel.CONFLATED)
            timelineTriggers[threadId] = trigger
            trigger.trySend(Unit)
            scope.launch(Dispatchers.IO) { for (u in trigger) readTimeline(threadId) }
        }
        return flow.asStateFlow()
    }

    /** Runs [block] on the client off the main thread; core errors become [UiException]. */
    suspend fun <T> call(block: suspend CoreClient.() -> T): Result<T> = try {
        Result.success(withContext(Dispatchers.IO) { client().block() })
    } catch (e: Throwable) {
        e.rethrowIfCancelled()
        Result.failure(UiException(e.toUiError(), e))
    }

    /** Starts the core (reconnect loop) when an endpoint is already registered. Never throws. */
    fun ensureStarted() {
        scope.launch(Dispatchers.IO) {
            try {
                if (secureStore.get(CURRENT_ENDPOINT_KEY) != null) client().start()
            } catch (e: Throwable) {
                e.rethrowIfCancelled()
                log("core start failed: ${e.javaClass.simpleName}: ${e.message}")
                _notices.tryEmit("Could not start the connection")
            }
        }
    }

    /** Whether a Fondation Connect session is stored. Reads the secure store: call off the main thread. */
    fun isSignedIn(): Boolean = secureStore.get(ACCOUNT_SESSION_KEY) != null

    /** Whether a machine is already registered. Reads the secure store: call off the main thread. */
    fun hasEndpoint(): Boolean = secureStore.get(CURRENT_ENDPOINT_KEY) != null

    /** [hasEndpoint] on [Dispatchers.IO], safe to call from the main thread. */
    suspend fun hasRegisteredEndpoint(): Boolean = withContext(Dispatchers.IO) { hasEndpoint() }

    /** Identifier of the machine we are attached to (current endpoint), or null. Off the main thread. */
    suspend fun currentMachine(): String? = withContext(Dispatchers.IO) { secureStore.get(CURRENT_ENDPOINT_KEY) }

    /** The last "token|machine" pair registered for push, persisted across restarts. */
    suspend fun lastPushRegistration(): String? = withContext(Dispatchers.IO) { secureStore.get(PUSH_REGISTERED_KEY) }

    suspend fun savePushRegistration(value: String) = withContext(Dispatchers.IO) { secureStore.set(PUSH_REGISTERED_KEY, value) }

    suspend fun registerPushToken(platform: PushPlatform, token: String, sandbox: Boolean): Result<Unit> =
        call { registerPushToken(platform, token, sandbox) }

    private companion object {
        const val PUSH_REGISTERED_KEY = "push_registered"
        const val ACCOUNT_SESSION_KEY = "account_session"
        const val CURRENT_ENDPOINT_KEY = "current_endpoint"
    }
}
