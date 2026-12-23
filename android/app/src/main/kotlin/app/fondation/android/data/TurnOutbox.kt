package app.fondation.android.data

import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.DeviceState
import uniffi.fondation_client_core.DirectSend
import uniffi.fondation_client_core.FondationClient
import uniffi.fondation_client_core.MessageOutbox
import uniffi.fondation_client_core.OutboxMessage
import uniffi.fondation_client_core.OutgoingTurn
import uniffi.fondation_client_core.RejectedMessage
import uniffi.fondation_client_core.TargetThread

/** The outbox of the core: what waits is on the disk, and a message runs once whatever is lost. */
interface TurnOutbox {
    fun messages(threadId: String): List<OutboxMessage>
    fun holds(threadId: String): Boolean
    fun hasQueued(machine: String): Boolean
    fun enqueue(machine: String, turn: OutgoingTurn)
    fun take(id: String): OutgoingTurn?
    fun takeRejected(threadId: String): List<RejectedMessage>
    suspend fun send(machine: String, turn: OutgoingTurn, target: TargetThread?): DirectSend
    suspend fun retry(machine: String, id: String, target: TargetThread?): DirectSend?
    suspend fun flush(machine: String, threads: Map<String, TargetThread>)
}

class CoreTurnOutbox(client: FondationClient, state: DeviceState) : TurnOutbox {
    private val box = MessageOutbox(client, state)
    override fun messages(threadId: String) = box.messages(threadId, System.currentTimeMillis())
    override fun holds(threadId: String) = box.holds(threadId)
    override fun hasQueued(machine: String) = box.hasQueued(machine)
    override fun enqueue(machine: String, turn: OutgoingTurn) { box.enqueue(machine, turn) }
    override fun take(id: String) = box.take(id)
    override fun takeRejected(threadId: String) = box.takeRejected(threadId)
    override suspend fun send(machine: String, turn: OutgoingTurn, target: TargetThread?) = box.send(machine, turn, target)
    override suspend fun retry(machine: String, id: String, target: TargetThread?) = box.retry(machine, id, target)
    override suspend fun flush(machine: String, threads: Map<String, TargetThread>) = box.flush(machine, threads)
}

/** The messages of this phone that the machine does not have yet. One for the app. */
class MessageQueue(private val repo: FondationRepository, private val state: suspend () -> DeviceState, private val scope: CoroutineScope) {
    private val lock = Mutex()
    @Volatile private var box: TurnOutbox? = null
    private val _messages = MutableStateFlow<Map<String, List<OutboxMessage>>>(emptyMap())
    /** By thread, oldest first. Only the threads that were [follow]ed or written to. */
    val messages: StateFlow<Map<String, List<OutboxMessage>>> = _messages.asStateFlow()
    private val threads = ConcurrentHashMap.newKeySet<String>()

    private suspend fun box(): TurnOutbox = box ?: lock.withLock { box ?: state().let { s -> repo.call { outbox(s) }.getOrThrow() }.also { box = it } }
    private val machine get() = repo.currentMachine().orEmpty()

    /** Sends what waits as soon as the machine answers, then every 5 s. */
    fun start() = scope.launch {
        repo.connection.collectLatest { c ->
            if (c != ConnectionState.ONLINE) return@collectLatest
            while (true) {
                val b = runCatching { box() }.getOrNull() ?: return@collectLatest
                if (b.hasQueued(machine)) { b.flush(machine, targets()); refresh() }
                delay(5_000)
            }
        }
    }

    suspend fun follow(threadId: String) { threads += threadId; box(); refresh() }
    suspend fun holds(threadId: String): Boolean = box().holds(threadId)

    private fun refresh() { val b = box ?: return; _messages.update { threads.associateWith(b::messages).filterValues { it.isNotEmpty() } } }

    /** Kept on the disk; it goes by itself. An error: it is not saved, the text stays where it was. */
    suspend fun queue(turn: OutgoingTurn) { threads += turn.threadId; box().enqueue(machine, turn); refresh() }

    suspend fun send(turn: OutgoingTurn, target: TargetThread?): DirectSend = shown(turn.threadId) { box().send(machine, turn, target) }
    suspend fun retry(threadId: String, id: String, target: TargetThread?): DirectSend? = shown(threadId) { box().retry(machine, id, target) }
    /** "Edit" and "Delete". Null: it is on its way or gone. */
    suspend fun take(id: String): OutgoingTurn? = box().take(id).also { refresh() }
    suspend fun takeRejected(threadId: String): List<RejectedMessage> = box().takeRejected(threadId)

    /** A send that lasts shows its bubble: the core says from when. */
    private suspend fun <T> shown(threadId: String, call: suspend () -> T): T {
        threads += threadId
        val watch = scope.launch { while (true) { refresh(); delay(300) } }
        return try { call() } finally { watch.cancel(); refresh() }
    }

    private fun targets(): Map<String, TargetThread> = repo.shell.value?.activeThreads.orEmpty().associate { it.id to TargetThread(it.providerInstanceId, it.status) }
}
