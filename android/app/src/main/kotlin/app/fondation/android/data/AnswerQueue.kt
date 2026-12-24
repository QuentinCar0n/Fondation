package app.fondation.android.data

import uniffi.fondation_client_core.AnswerResult
import uniffi.fondation_client_core.ApprovalAnswers
import uniffi.fondation_client_core.DeviceState
import uniffi.fondation_client_core.FondationClient
import uniffi.fondation_client_core.NotificationAnswer

/** The answers given from a notification: on the disk first, sent until the machine has them. */
interface AnswerQueue {
    val isEmpty: Boolean
    val nextAttemptAtMs: Long?
    /** Null: nothing to post, a [flush] meanwhile has the result. */
    suspend fun answer(machine: String, answer: NotificationAnswer): AnswerResult?
    suspend fun flush(machine: String, allDue: Boolean): List<AnswerResult>
}

class CoreAnswerQueue(client: FondationClient, state: DeviceState) : AnswerQueue {
    private val answers = ApprovalAnswers(client, state)
    override val isEmpty get() = answers.isEmpty()
    override val nextAttemptAtMs get() = answers.nextAttemptAtMs()
    override suspend fun answer(machine: String, answer: NotificationAnswer) = answers.answer(machine, answer)
    override suspend fun flush(machine: String, allDue: Boolean) = answers.flush(machine, allDue)
}
