package app.fondation.android.data

import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.CompletableDeferred
import uniffi.fondation_client_core.DirectSend
import uniffi.fondation_client_core.MessageSendOutcome
import uniffi.fondation_client_core.MessageSendState
import uniffi.fondation_client_core.OutboxMessage
import uniffi.fondation_client_core.OutgoingTurn
import uniffi.fondation_client_core.RejectedMessage
import uniffi.fondation_client_core.TargetThread
import uniffi.fondation_client_core.TurnSendResult
import uniffi.fondation_client_core.messageFootnote
import uniffi.fondation_client_core.messageSendOutcome

/** The outbox without a machine: [status] is the answer to each try. */
class FakeOutbox : TurnOutbox {
    val sent = CopyOnWriteArrayList<OutgoingTurn>()
    val list = CopyOnWriteArrayList<OutboxMessage>()
    val rejected = CopyOnWriteArrayList<RejectedMessage>()
    @Volatile var status = 200
    @Volatile var reason: String? = null
    @Volatile var gate: CompletableDeferred<Unit>? = null
    private var next = 0

    private fun put(turn: OutgoingTurn, state: MessageSendState) =
        OutboxMessage("m${next++}", 0, state, messageFootnote(state, 0L, 1_000L), null, turn).also { list += it }

    override fun messages(threadId: String) = list.filter { it.turn.threadId == threadId }
    override fun holds(threadId: String) = list.any { it.turn.threadId == threadId && it.state != MessageSendState.SENDING }
    override fun hasQueued(machine: String) = list.any { it.state == MessageSendState.QUEUED }
    override fun enqueue(machine: String, turn: OutgoingTurn) { put(turn, MessageSendState.QUEUED) }
    override fun take(id: String): OutgoingTurn? = list.firstOrNull { it.id == id }?.also { list -= it }?.turn
    override fun takeRejected(threadId: String) = rejected.toList().also { rejected.clear() }
    override suspend fun send(machine: String, turn: OutgoingTurn, target: TargetThread?): DirectSend = perform(put(turn, MessageSendState.SENDING))
    override suspend fun retry(machine: String, id: String, target: TargetThread?): DirectSend? = list.firstOrNull { it.id == id }?.let { perform(it) }

    private suspend fun perform(m: OutboxMessage): DirectSend {
        sent += m.turn
        gate?.await()
        val outcome = messageSendOutcome(status.toUShort(), m.turn.attachments.isNotEmpty())
        list -= m
        if (outcome == MessageSendOutcome.QUEUE) put(m.turn, MessageSendState.QUEUED)
        if (outcome == MessageSendOutcome.FAIL) put(m.turn, MessageSendState.FAILED)
        return DirectSend(outcome, TurnSendResult(status.toUShort(), reason, null))
    }

    override suspend fun flush(machine: String, threads: Map<String, TargetThread>) { list.filter { it.state == MessageSendState.QUEUED }.forEach { perform(it) } }
}
