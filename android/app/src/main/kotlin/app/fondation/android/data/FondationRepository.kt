package app.fondation.android.data

import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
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
    private val secureStore: SecureStore? = null,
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

    private val observer = object : ClientObserver {
        override fun onEvent(event: ClientEvent) {
            when (event) {
                is ClientEvent.ConnectionStateChanged -> _connection.value = event.state
                ClientEvent.ShellChanged -> scope.launch(Dispatchers.IO) { readShell() }
                is ClientEvent.TimelineDelta -> {
                    if (timelines.containsKey(event.threadId)) {
                        scope.launch(Dispatchers.IO) { readTimeline(event.threadId) }
                    }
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
        runCatching { _shell.value = client().shell() }.onFailure { it.rethrowIfCancelled() }
    }

    private suspend fun readTimeline(threadId: String) {
        val flow = timelines[threadId] ?: return
        runCatching { flow.value = client().timeline(threadId) }.onFailure { it.rethrowIfCancelled() }
    }

    /** One flow per thread, filled on first use and refreshed on every delta of that thread. */
    fun timeline(threadId: String): StateFlow<List<TimelineItemView>> {
        var created = false
        val flow = timelines.computeIfAbsent(threadId) {
            created = true
            MutableStateFlow(emptyList())
        }
        if (created) scope.launch(Dispatchers.IO) { readTimeline(threadId) }
        return flow.asStateFlow()
    }

    /** Runs [block] on the client off the main thread; core errors become [UiException]. */
    suspend fun <T> call(block: suspend CoreClient.() -> T): Result<T> = try {
        Result.success(withContext(Dispatchers.IO) { client().block() })
    } catch (e: Throwable) {
        e.rethrowIfCancelled()
        Result.failure(UiException(e.toUiError(), e))
    }

    /** Starts the core (reconnect loop) when an endpoint is already registered. */
    fun ensureStarted() {
        val store = secureStore ?: return
        scope.launch(Dispatchers.IO) {
            if (store.get(CURRENT_ENDPOINT_KEY) != null) client().start()
        }
    }

    private companion object {
        const val CURRENT_ENDPOINT_KEY = "current_endpoint"
    }
}
