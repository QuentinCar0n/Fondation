package app.fondation.android.data

import uniffi.fondation_client_core.*

/** The part of [FondationClient] the app uses, so that JVM tests can fake the core. */
interface CoreClient : ThreadCalls {
    fun connectionState(): ConnectionState
    suspend fun attach(baseUrl: String, apiToken: String?)
    suspend fun refreshShell()
    fun shell(): ShellView?
    fun start()
    fun stop()
    suspend fun pair(link: String): PairOutcome
    suspend fun resumePairing(requestId: String): PairOutcome
    suspend fun openThread(threadId: String)
    fun timeline(threadId: String): List<TimelineItemView>
    suspend fun sendMessage(threadId: String, text: String, options: SendOptions): SendReceipt
    suspend fun createThread(
        projectId: String,
        providerInstanceId: String,
        text: String,
        threadId: String?,
        options: SendOptions,
    ): CreatedThread
    suspend fun answerApproval(threadId: String, requestId: String, approve: Boolean)
    suspend fun answerQuestion(threadId: String, requestId: String, text: String)
    suspend fun interrupt(threadId: String)
    suspend fun accountRequestCode(serviceUrl: String, email: String)
    suspend fun accountSignInWithCode(serviceUrl: String, email: String, code: String, deviceName: String?)
    suspend fun accountMachines(): List<MachineView>
    suspend fun attachViaConnect(machineId: String)
    suspend fun accountSignOut()
    suspend fun registerPushToken(platform: PushPlatform, token: String, sandbox: Boolean)
    fun accountDeviceId(): String?
    fun accountDevicePending(): Boolean
    fun accountApprovalCode(): String?
    /** The messages that wait, kept in the state of the phone. */
    fun outbox(state: DeviceState): TurnOutbox
    /** The answers given from a notification, kept in the state of the phone. */
    fun answers(state: DeviceState): AnswerQueue
    suspend fun putKv(key: String, valueJson: String)
    /** Any route of the daemon. An answer outside 2xx comes back with its status. */
    suspend fun request(method: RequestMethod, path: String, query: List<QueryItem>, bodyJson: String?, options: RequestOptions): JsonResponse
}
