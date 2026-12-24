package app.fondation.android.data

import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.update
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

    // Buffered until the one collector (the activity) reads them, so a notice posted before the
    // UI is up (a failed start at launch) is still shown, once.
    private val _approvals = Channel<Pair<String, String>>(64)
    /** (thread id, request id) of each approval the core reports. One collector. */
    val approvals: Flow<Pair<String, String>> = _approvals.receiveAsFlow()

    private val _notices = Channel<String>(64)
    /** Messages for the user (core notices, failed reads, failed start). One collector. */
    val notices: Flow<String> = _notices.receiveAsFlow()

    private val noticeLock = Any()
    private var lastNotice: String? = null
    private var lastNoticeAtMs = 0L

    private val _attached = MutableStateFlow<String?>(null)
    /**
     * The machine the client is attached to in this process: `lan:<endpoint>` or
     * `connect:<machine id>`, null before the first attach (and after a sign-out from Connect).
     */
    val attached: StateFlow<String?> = _attached.asStateFlow()

    private val _chosen = MutableStateFlow<String?>(null)
    /** The machine the app works with, attached or not yet: same values as [attached]. */
    val chosen: StateFlow<String?> = _chosen.asStateFlow()

    private val _trouble = MutableStateFlow<UiError?>(null)
    /** Why the last attach failed; null once the machine answers. */
    val trouble: StateFlow<UiError?> = _trouble.asStateFlow()

    @Volatile private var startJob: Job? = null

    /** One counter per thread on screen, grown at each change of the thread. */
    private val changes = ConcurrentHashMap<String, MutableStateFlow<Long>>()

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
                is ClientEvent.ConnectionStateChanged -> {
                    _connection.value = event.state
                    if (event.state == ConnectionState.ONLINE) _trouble.value = null
                    if (event.state in FORGET_PUSH_STATES) scope.launch(Dispatchers.IO) { forgetPushRegistration() }
                }
                ClientEvent.ShellChanged -> shellTrigger.trySend(Unit)
                is ClientEvent.TimelineDelta -> {
                    timelineTriggers[event.threadId]?.trySend(Unit)
                    changed(event.threadId)
                }
                is ClientEvent.ApprovalRequested -> _approvals.trySend(event.threadId to event.requestId)
                is ClientEvent.NoticePosted -> notice(event.message)
                // No screen reads stream events yet: nothing is subscribed.
                is ClientEvent.StreamEvent, ClientEvent.StreamResynced -> Unit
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
        notice("Could not refresh $what")
    }

    /** Says something to the user, whatever screen is shown. */
    fun tell(message: String) = notice(message)

    /** Posts [message] unless the same one was posted in the last [NOTICE_DEDUPE_MS]. */
    private fun notice(message: String, nowMs: Long = System.currentTimeMillis()) {
        synchronized(noticeLock) {
            if (message == lastNotice && nowMs - lastNoticeAtMs < NOTICE_DEDUPE_MS) return
            lastNotice = message
            lastNoticeAtMs = nowMs
        }
        _notices.trySend(message)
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

    /** Grows at each change of [threadId]: its items, its state, its first page. */
    fun changes(threadId: String): StateFlow<Long> = changes.computeIfAbsent(threadId) { MutableStateFlow(0) }.asStateFlow()

    private fun changed(threadId: String) { changes[threadId]?.update { it + 1 } }

    /**
     * Opens [threadId] in the core. The core announces no delta for the first page of a thread, nor
     * for its offline copy, shown when the machine cannot be reached: the change is told here.
     */
    suspend fun openThread(threadId: String): Result<Unit> = call { openThread(threadId) }.also {
        timelineTriggers[threadId]?.trySend(Unit)
        changed(threadId)
    }

    /** Runs [block] on the client off the main thread; core errors become [UiException]. */
    suspend fun <T> call(block: suspend CoreClient.() -> T): Result<T> = try {
        Result.success(withContext(Dispatchers.IO) { client().block() })
    } catch (e: Throwable) {
        e.rethrowIfCancelled()
        Result.failure(UiException(e.toUiError(), e))
    }

    /**
     * At launch: attaches again to the machine chosen earlier (the Connect machine when one is
     * stored, else the paired endpoint), then starts the reconnect loop. The core keeps no
     * transport across a restart, so `start()` alone would stay offline. Never throws; a second
     * call while one runs does nothing.
     */
    fun ensureStarted() {
        if (startJob?.isActive == true) return
        startJob = scope.launch(Dispatchers.IO) {
            try {
                val machine = storedMachine() ?: return@launch
                _chosen.value = machine
                if (machine.startsWith(CONNECT_PREFIX)) attachConnect(machine.removePrefix(CONNECT_PREFIX))
                else attachLan(machine.removePrefix(LAN_PREFIX))
            } catch (e: Throwable) {
                e.rethrowIfCancelled()
                log("core start failed: ${e.javaClass.simpleName}: ${e.message}")
                notice("Could not start the connection")
            }
        }
    }

    private fun storedMachine(): String? =
        secureStore.get(CONNECT_MACHINE_KEY)?.let { CONNECT_PREFIX + it } ?: secureStore.get(CURRENT_ENDPOINT_KEY)?.let { LAN_PREFIX + it }

    /**
     * Moves to another machine this phone already knows; the connection comes up by itself. False:
     * the phone is not paired at this address, nothing changes.
     */
    suspend fun use(machine: String): Boolean {
        val lan = machine.startsWith(LAN_PREFIX)
        if (lan && call { usePairedMachine(machine.removePrefix(LAN_PREFIX)) }.getOrDefault(false) == false) return false
        leave()
        withContext(Dispatchers.IO) {
            if (lan) secureStore.remove(CONNECT_MACHINE_KEY) else secureStore.set(CONNECT_MACHINE_KEY, machine.removePrefix(CONNECT_PREFIX))
        }
        ensureStarted()
        return true
    }

    /** Again now, instead of at the next try of the loop. A Connect machine gets a new tunnel. */
    suspend fun retryNow() {
        startJob?.cancelAndJoin()
        ensureStarted()
    }

    /** Works with no machine until the next [use]. What was on screen belonged to the old one. */
    suspend fun leave() {
        startJob?.cancelAndJoin()
        call { stop() }
        _attached.value = null
        _chosen.value = null
        _trouble.value = null
        _shell.value = null
    }

    /** The phone no longer knows this machine. The current one is left. */
    suspend fun forget(machine: String) {
        if (_chosen.value == machine) leave()
        if (machine.startsWith(LAN_PREFIX)) call { forgetPairedMachine(machine.removePrefix(LAN_PREFIX)) }
        else withContext(Dispatchers.IO) { if (secureStore.get(CONNECT_MACHINE_KEY) == machine.removePrefix(CONNECT_PREFIX)) secureStore.remove(CONNECT_MACHINE_KEY) }
    }

    private suspend fun attachLan(endpoint: String) {
        val c = client()
        try {
            c.attach(endpoint, null)
        } catch (e: Throwable) {
            // Only the first shell load failed: the transport stays installed and start() retries.
            e.rethrowIfCancelled()
            log("attach failed, the stream retries: ${e.javaClass.simpleName}")
            _trouble.value = e.toUiError()
        }
        _attached.value = LAN_PREFIX + endpoint
        c.start()
    }

    /** Retries while the network or the service is the problem; stops on anything else. */
    private suspend fun attachConnect(machineId: String) {
        val c = client()
        var waitMs = CONNECT_RETRY_FIRST_MS
        while (true) {
            if (secureStore.get(CONNECT_MACHINE_KEY) != machineId) return // signed out meanwhile
            val failure = try {
                c.attachViaConnect(machineId)
                null
            } catch (e: Throwable) {
                e.rethrowIfCancelled()
                e.toUiError()
            }
            if (failure == null) break
            log("connect attach failed: $failure")
            _trouble.value = failure
            val retry = failure == UiError.Network || (failure is UiError.Server && failure.code >= 500)
            if (!retry) {
                notice(
                    if (failure == UiError.Unauthorized) "Sign in again to reach your computer."
                    else "Could not reach your computer through Fondation Connect.",
                )
                return
            }
            delay(waitMs)
            waitMs = (waitMs * 2).coerceAtMost(CONNECT_RETRY_MAX_MS)
        }
        _attached.value = CONNECT_PREFIX + machineId
        c.start()
    }

    /** After a successful local pairing: the paired endpoint is the machine from now on. */
    suspend fun rememberPairedMachine() = withContext(Dispatchers.IO) {
        secureStore.remove(CONNECT_MACHINE_KEY)
        _attached.value = secureStore.get(CURRENT_ENDPOINT_KEY)?.let { LAN_PREFIX + it }
        _chosen.value = _attached.value
    }

    /** After a successful Connect attach: kept so the next launch attaches to it again. */
    suspend fun rememberConnectMachine(machineId: String) = withContext(Dispatchers.IO) {
        secureStore.set(CONNECT_MACHINE_KEY, machineId)
        _attached.value = CONNECT_PREFIX + machineId
        _chosen.value = _attached.value
    }

    /** After a sign-out: the Connect machine and the push registration go with the account. */
    suspend fun forgetAccount() = withContext(Dispatchers.IO) {
        secureStore.remove(CONNECT_MACHINE_KEY)
        if (_attached.value?.startsWith(CONNECT_PREFIX) == true) _attached.value = null
        if (_chosen.value?.startsWith(CONNECT_PREFIX) == true) _chosen.value = null
        forgetPushRegistration()
    }

    /** The service clears the push token on logout: register it again on the next session. */
    private fun forgetPushRegistration() {
        secureStore.remove(PUSH_REGISTERED_KEY)
    }

    /** The Connect machine (account host id) the client is attached to, or null. */
    fun attachedConnectMachine(): String? = _attached.value?.takeIf { it.startsWith(CONNECT_PREFIX) }?.removePrefix(CONNECT_PREFIX)

    /** Whether a Fondation Connect session is stored. Reads the secure store: call off the main thread. */
    fun isSignedIn(): Boolean = secureStore.get(ACCOUNT_SESSION_KEY) != null

    /** [isSignedIn] on [Dispatchers.IO], safe to call from the main thread. */
    suspend fun isSignedInAsync(): Boolean = withContext(Dispatchers.IO) { isSignedIn() }

    /**
     * Whether a machine is already chosen: a paired endpoint or a Fondation Connect machine.
     * Reads the secure store: call off the main thread.
     */
    fun hasMachine(): Boolean =
        secureStore.get(CONNECT_MACHINE_KEY) != null || secureStore.get(CURRENT_ENDPOINT_KEY) != null

    /** [hasMachine] on [Dispatchers.IO], safe to call from the main thread. */
    suspend fun hasRegisteredMachine(): Boolean = withContext(Dispatchers.IO) { hasMachine() }

    /** The machine the client is attached to in this process (see [attached]), or null. */
    fun currentMachine(): String? = _attached.value

    /** Stable id of this install, created on first use: the key of its registration on machines. */
    suspend fun installId(): String = withContext(Dispatchers.IO) {
        secureStore.get(INSTALL_ID_KEY) ?: UUID.randomUUID().toString().also { secureStore.set(INSTALL_ID_KEY, it) }
    }

    /** This device's id in the Fondation account, or null when not signed in. */
    suspend fun accountDeviceId(): String? = call { accountDeviceId() }.getOrNull()

    /** Writes a client KV entry of the attached machine's daemon. */
    suspend fun putKv(key: String, valueJson: String): Result<Unit> = call { putKv(key, valueJson) }

    /** The last "token|account device" pair registered for push, persisted across restarts. */
    suspend fun lastPushRegistration(): String? = withContext(Dispatchers.IO) { secureStore.get(PUSH_REGISTERED_KEY) }

    suspend fun savePushRegistration(value: String) = withContext(Dispatchers.IO) { secureStore.set(PUSH_REGISTERED_KEY, value) }

    suspend fun registerPushToken(platform: PushPlatform, token: String, sandbox: Boolean): Result<Unit> =
        call { registerPushToken(platform, token, sandbox) }

    companion object {
        const val LAN_PREFIX = "lan:"
        const val CONNECT_PREFIX = "connect:"
        private const val PUSH_REGISTERED_KEY = "push_registered"
        private const val ACCOUNT_SESSION_KEY = "account_session"
        // Written by the core when pairing.
        private const val CURRENT_ENDPOINT_KEY = "current_endpoint"
        // App-owned: the core does not persist the Connect machine.
        private const val CONNECT_MACHINE_KEY = "app_connect_machine"
        private const val INSTALL_ID_KEY = "app_install_id"
        private const val NOTICE_DEDUPE_MS = 10_000L
        private const val CONNECT_RETRY_FIRST_MS = 2_000L
        private const val CONNECT_RETRY_MAX_MS = 60_000L
        private val FORGET_PUSH_STATES = setOf(
            ConnectionState.REVOKED,
            ConnectionState.SIGN_IN_REQUIRED,
            ConnectionState.ACCOUNT_ROOT_CHANGED,
        )
    }
}
