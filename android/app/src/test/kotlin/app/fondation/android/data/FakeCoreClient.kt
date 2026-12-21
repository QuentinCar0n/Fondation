package app.fondation.android.data

import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import uniffi.fondation_client_core.*

/** Pure JVM fake: never touches the native library. */
class FakeCoreClient : CoreClient {
    /** Set by the test while it delivers an event on the "core" thread. */
    val inCallback = ThreadLocal.withInitial { false }
    val violations = CopyOnWriteArrayList<String>()

    @Volatile var state = ConnectionState.OFFLINE
    @Volatile var shellImpl: (() -> ShellView?)? = null
    @Volatile var shellValue: ShellView? = null
    val timelines = HashMap<String, List<TimelineItemView>>()
    val shellReads = AtomicInteger()
    val timelineReads = CopyOnWriteArrayList<String>()
    val starts = AtomicInteger()
    @Volatile var sendFailure: Throwable? = null
    @Volatile var createFailure: Throwable? = null
    data class CreateCall(val projectId: String, val provider: String, val text: String, val threadId: String?, val options: SendOptions)
    val createCalls = CopyOnWriteArrayList<CreateCall>()
    val refreshes = AtomicInteger()

    private fun guard(name: String) {
        if (inCallback.get()) {
            violations.add(name)
            throw IllegalStateException("client call $name during onEvent")
        }
    }

    override fun connectionState(): ConnectionState { guard("connectionState"); return state }
    override suspend fun attach(baseUrl: String, apiToken: String?) { guard("attach") }
    override suspend fun refreshShell() { guard("refreshShell"); refreshes.incrementAndGet() }
    override fun shell(): ShellView? { guard("shell"); shellReads.incrementAndGet(); return shellImpl?.invoke() ?: shellValue }
    override fun start() { guard("start"); starts.incrementAndGet() }
    override fun stop() { guard("stop") }
    @Volatile var pairImpl: suspend (String) -> PairOutcome = { PairOutcome.Paired("c") }
    @Volatile var resumeImpl: suspend (String) -> PairOutcome = { PairOutcome.Paired("c") }
    val pairLinks = CopyOnWriteArrayList<String>()
    val resumeCalls = AtomicInteger()
    override suspend fun pair(link: String): PairOutcome { pairLinks.add(link); return pairImpl(link) }
    override suspend fun resumePairing(requestId: String): PairOutcome { resumeCalls.incrementAndGet(); return resumeImpl(requestId) }
    val openedThreads = CopyOnWriteArrayList<String>()
    override suspend fun openThread(threadId: String) { guard("openThread"); openedThreads.add(threadId) }
    /** When set, createThread and sendMessage wait on it (to edit a draft while a send is in flight). */
    @Volatile var gate: kotlinx.coroutines.CompletableDeferred<Unit>? = null
    data class SendCall(val threadId: String, val text: String, val options: SendOptions)
    val sendCalls = CopyOnWriteArrayList<SendCall>()
    val approvalCalls = CopyOnWriteArrayList<Triple<String, String, Boolean>>()
    val questionCalls = CopyOnWriteArrayList<Triple<String, String, String>>()
    val interrupts = CopyOnWriteArrayList<String>()
    override fun timeline(threadId: String): List<TimelineItemView> {
        guard("timeline"); timelineReads.add(threadId); return timelines[threadId].orEmpty()
    }
    override suspend fun sendMessage(threadId: String, text: String, options: SendOptions): SendReceipt {
        sendCalls.add(SendCall(threadId, text, options))
        gate?.await()
        sendFailure?.let { throw it }
        return SendReceipt("run", "key")
    }
    override suspend fun createThread(
        projectId: String, providerInstanceId: String, text: String, threadId: String?, options: SendOptions,
    ): CreatedThread {
        createCalls.add(CreateCall(projectId, providerInstanceId, text, threadId, options))
        gate?.await()
        createFailure?.let { throw it }
        return CreatedThread("t", "r", options.idempotencyKey ?: "k")
    }
    @Volatile var approvalGate: kotlinx.coroutines.CompletableDeferred<Unit>? = null
    @Volatile var approvalFailure: Throwable? = null
    override suspend fun answerApproval(threadId: String, requestId: String, approve: Boolean) {
        approvalCalls.add(Triple(threadId, requestId, approve))
        approvalGate?.await()
        approvalFailure?.let { throw it }
    }
    override suspend fun answerQuestion(threadId: String, requestId: String, text: String) { questionCalls.add(Triple(threadId, requestId, text)) }
    override suspend fun interrupt(threadId: String) { interrupts.add(threadId) }
    /** Account calls, recorded as "name:args". */
    val accountCalls = CopyOnWriteArrayList<String>()
    @Volatile var machines: List<MachineView> = emptyList()
    override suspend fun accountRequestCode(serviceUrl: String, email: String) { accountCalls.add("code:$serviceUrl:$email") }
    override suspend fun accountSignInWithCode(serviceUrl: String, email: String, code: String, deviceName: String?) {
        accountCalls.add("signin:$serviceUrl:$email:$code:$deviceName")
    }
    override suspend fun accountMachines(): List<MachineView> { accountCalls.add("machines"); return machines }
    @Volatile var attachImpl: suspend (String) -> Unit = {}
    override suspend fun attachViaConnect(machineId: String) { accountCalls.add("attach:$machineId"); attachImpl(machineId) }
    override suspend fun accountSignOut() { accountCalls.add("signout") }
    val pushCalls = CopyOnWriteArrayList<Triple<PushPlatform, String, Boolean>>()
    override suspend fun registerPushToken(platform: PushPlatform, token: String, sandbox: Boolean) {
        pushCalls.add(Triple(platform, token, sandbox))
    }
}
