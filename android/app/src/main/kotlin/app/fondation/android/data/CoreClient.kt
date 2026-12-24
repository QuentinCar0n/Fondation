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
    /** An address and a code typed by hand. */
    suspend fun pairWithCode(address: String, code: String): PairOutcome
    /** The machines this phone has a token for. */
    fun pairedMachines(): List<PairedMachine>
    fun usePairedMachine(endpoint: String): Boolean
    /** The same machine at another address. False: no machine is paired at [from], or this one does not answer at [to]. */
    suspend fun movePairedMachine(from: String, to: String): Boolean
    fun forgetPairedMachine(endpoint: String)
    /** What a machine answers at its address, without a token. */
    suspend fun machineHealth(address: String): MachineHealth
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
    /** A thread with every choice of the new chat, without its message. */
    suspend fun createThreadWith(new: NewThread): NewThreadResult?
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
    fun accountSignedIn(): Boolean
    suspend fun accountProviders(serviceUrl: String): AccountProviders
    suspend fun accountSignInWithLink(serviceUrl: String, token: String, deviceName: String?)
    suspend fun accountSignInWithGithub(serviceUrl: String, code: String, deviceName: String?)
    /** The account as its screens show it; kept for the next launch, see [accountSnapshot]. */
    suspend fun accountOverview(deviceName: String?): AccountOverview
    fun accountSnapshot(): AccountOverview?
    /** A change of the account that this device signs. */
    suspend fun accountChange(change: AccountChange)
    suspend fun accountFindLink(code: String): AccountHost
    suspend fun accountRequestBytes(method: RequestMethod, path: String, query: List<QueryItem>, body: RequestBody?, options: BytesOptions): BytesResponse
    /** Starts the app of the machine being attached; [onStep] gets each step and its seconds. */
    suspend fun launchHostApp(onStep: (HostLaunchStep, Int) -> Unit): HostLaunchStep
    fun accountDevicePending(): Boolean
    fun accountApprovalCode(): String?
    /** The messages that wait, kept in the state of the phone. */
    fun outbox(state: DeviceState): TurnOutbox
    /** The answers given from a notification, kept in the state of the phone. */
    fun answers(state: DeviceState): AnswerQueue
    suspend fun putKv(key: String, valueJson: String)
    /** The thread was opened: its finished turn is no longer new. */
    fun markThreadVisited(threadId: String)
    fun markThreadUnread(threadId: String)
    /** Any route of the daemon. An answer outside 2xx comes back with its status. */
    suspend fun request(method: RequestMethod, path: String, query: List<QueryItem>, bodyJson: String?, options: RequestOptions): JsonResponse
}

/** What an approved device may do for its account. The codes are those the user compared on the two screens. */
sealed interface AccountChange {
    data class ApproveDevice(val id: String, val code: String) : AccountChange
    data class DenyDevice(val id: String) : AccountChange
    data class RevokeDevice(val id: String) : AccountChange
    data class ApproveRequest(val hostId: String, val code: String) : AccountChange
    data class RejectRequest(val hostId: String) : AccountChange
    data class LinkMachine(val code: String) : AccountChange
    data class Deregister(val hostId: String) : AccountChange
}
