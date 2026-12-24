package app.fondation.android.data

import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import uniffi.fondation_client_core.*

/** The machine of the tests. Only the models of the timeline are those of the core. */
class FakeCoreClient private constructor(
    /** The threads with real items, and the files of the machine. */
    val threadCalls: FakeThreadCalls,
) : CoreClient, ThreadCalls by threadCalls {
    constructor() : this(FakeThreadCalls())

    init { threadCalls.owner = this }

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
    /** Like the core: `start()` without a prior attach goes offline and does nothing. */
    val attaches = CopyOnWriteArrayList<String>()
    @Volatile var attached = false
    @Volatile var attachFailure: Throwable? = null
    override suspend fun attach(baseUrl: String, apiToken: String?) {
        guard("attach"); attaches.add(baseUrl); attached = true
        attachFailure?.let { throw it }
    }
    override suspend fun refreshShell() { guard("refreshShell"); refreshes.incrementAndGet() }
    override fun shell(): ShellView? { guard("shell"); shellReads.incrementAndGet(); return shellImpl?.invoke() ?: shellValue }
    /** Starts made while attached: what actually brings the connection up. */
    val liveStarts = AtomicInteger()
    override fun start() { guard("start"); starts.incrementAndGet(); if (attached) liveStarts.incrementAndGet() }
    override fun stop() { guard("stop") }
    @Volatile var pairImpl: suspend (String) -> PairOutcome = { PairOutcome.Paired("c") }
    @Volatile var resumeImpl: suspend (String) -> PairOutcome = { PairOutcome.Paired("c") }
    val pairLinks = CopyOnWriteArrayList<String>()
    val resumeCalls = AtomicInteger()
    override suspend fun pair(link: String): PairOutcome { pairLinks.add(link); return pairImpl(link).also { if (it is PairOutcome.Paired) attached = true } }
    override suspend fun resumePairing(requestId: String): PairOutcome { resumeCalls.incrementAndGet(); return resumeImpl(requestId) }
    data class CodeCall(val address: String, val code: String)
    val codeCalls = CopyOnWriteArrayList<CodeCall>()
    override suspend fun pairWithCode(address: String, code: String): PairOutcome { codeCalls.add(CodeCall(address, code)); return pairImpl(code).also { if (it is PairOutcome.Paired) attached = true } }
    /** The machines this phone has a token for. */
    val paired = CopyOnWriteArrayList<PairedMachine>()
    override fun pairedMachines(): List<PairedMachine> = paired
    override fun usePairedMachine(endpoint: String): Boolean = paired.any { it.endpoint == endpoint }.also { if (it) onUse(endpoint) }
    /** The core writes the machine in use in the secure store. */
    @Volatile var onUse: (String) -> Unit = {}
    override suspend fun movePairedMachine(from: String, to: String): Boolean {
        val i = paired.indexOfFirst { it.endpoint == from }
        if (i >= 0) paired[i] = paired[i].copy(endpoint = to)
        return i >= 0
    }
    override fun forgetPairedMachine(endpoint: String) { paired.removeAll { it.endpoint == endpoint } }
    @Volatile var health = MachineHealth(null, null, null, "connection refused")
    override suspend fun machineHealth(address: String) = health
    @Volatile var launchImpl: suspend ((HostLaunchStep, Int) -> Unit) -> HostLaunchStep = { HostLaunchStep.Done }
    override suspend fun launchHostApp(onStep: (HostLaunchStep, Int) -> Unit) = launchImpl(onStep).also { onStep(it, 0) }
    val openedThreads = CopyOnWriteArrayList<String>()
    @Volatile var openFailure: Throwable? = null
    override suspend fun openThread(threadId: String) {
        guard("openThread"); openedThreads.add(threadId)
        openFailure?.let { throw it }
    }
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
    val box = FakeOutbox()
    @Volatile var answerQueue: AnswerQueue = object : AnswerQueue {
        override val isEmpty = true
        override val nextAttemptAtMs: Long? = null
        override suspend fun answer(machine: String, answer: NotificationAnswer): AnswerResult = error("no queue")
        override suspend fun flush(machine: String, allDue: Boolean): List<AnswerResult> = emptyList()
    }
    override fun answers(state: DeviceState): AnswerQueue = answerQueue
    override fun outbox(state: DeviceState): TurnOutbox = box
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
    @Volatile var newThreadImpl: (suspend (NewThread) -> NewThreadResult)? = null
    val newThreads = CopyOnWriteArrayList<NewThread>()
    override suspend fun createThreadWith(new: NewThread): NewThreadResult? { newThreads.add(new); newThreadImpl?.let { return it(new) }; return NewThreadResult(new.threadId ?: "tw", new.idempotencyKey ?: "k", 200u, null) }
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
        accountCalls.add("signin:$serviceUrl:$email:$code:$deviceName"); signedIn = true
    }
    @Volatile var machinesImpl: (suspend () -> List<MachineView>)? = null
    override suspend fun accountMachines(): List<MachineView> { accountCalls.add("machines"); return machinesImpl?.invoke() ?: machines }
    @Volatile var attachImpl: suspend (String) -> Unit = {}
    override suspend fun attachViaConnect(machineId: String) { accountCalls.add("attach:$machineId"); attachImpl(machineId); attached = true }
    override suspend fun accountSignOut() { accountCalls.add("signout"); signedIn = false }
    @Volatile var signedIn = false
    @Volatile var providers = AccountProviders(email = true, apple = false, github = true, passkey = false)
    @Volatile var overviewImpl: suspend () -> AccountOverview = { throw AccountException.SignedOut() }
    @Volatile var snapshot: AccountOverview? = null
    @Volatile var changeImpl: suspend (AccountChange) -> Unit = {}
    @Volatile var linkImpl: suspend (String) -> AccountHost = { throw AccountException.Unreachable() }
    override fun accountSignedIn(): Boolean = signedIn
    override suspend fun accountProviders(serviceUrl: String) = providers
    override suspend fun accountSignInWithLink(serviceUrl: String, token: String, deviceName: String?) { accountCalls.add("link:$token"); signedIn = true }
    override suspend fun accountSignInWithGithub(serviceUrl: String, code: String, deviceName: String?) { accountCalls.add("github:$code"); signedIn = true }
    override suspend fun accountOverview(deviceName: String?): AccountOverview { accountCalls.add("overview"); return overviewImpl() }
    override fun accountSnapshot(): AccountOverview? = snapshot
    override suspend fun accountChange(change: AccountChange) { accountCalls.add("$change"); changeImpl(change) }
    override suspend fun accountFindLink(code: String): AccountHost { accountCalls.add("find:$code"); return linkImpl(code) }
    override suspend fun accountRequestBytes(method: RequestMethod, path: String, query: List<QueryItem>, body: RequestBody?, options: BytesOptions): BytesResponse {
        accountCalls.add("$method $path"); return BytesResponse(404u, emptyList(), 0u, null, null)
    }
    val pushCalls = CopyOnWriteArrayList<Triple<PushPlatform, String, Boolean>>()
    @Volatile var pushFailure: Throwable? = null
    override suspend fun registerPushToken(platform: PushPlatform, token: String, sandbox: Boolean) {
        pushCalls.add(Triple(platform, token, sandbox))
        pushFailure?.let { throw it }
    }
    @Volatile var deviceId: String? = "dev_android"
    @Volatile var pending = false
    @Volatile var approvalCode: String? = null
    override fun accountDeviceId(): String? = deviceId
    override fun accountDevicePending(): Boolean = pending
    override fun accountApprovalCode(): String? = approvalCode
    val kvWrites = CopyOnWriteArrayList<Pair<String, String>>()
    @Volatile var kvFailure: Throwable? = null
    override suspend fun putKv(key: String, valueJson: String) {
        guard("putKv"); kvWrites.add(key to valueJson)
        kvFailure?.let { throw it }
    }
    val visits = CopyOnWriteArrayList<String>()
    override fun markThreadVisited(threadId: String) { visits.add("seen:$threadId") }
    override fun markThreadUnread(threadId: String) { visits.add("unread:$threadId") }
    /** Routes asked through the generic call, as "GET /path?a=b", and what they answer. */
    val requests = CopyOnWriteArrayList<String>()
    @Volatile var requestImpl: (method: RequestMethod, path: String, body: String?) -> JsonResponse = { _, _, _ -> JsonResponse(404u, null, null, emptyList()) }
    override suspend fun request(method: RequestMethod, path: String, query: List<QueryItem>, bodyJson: String?, options: RequestOptions): JsonResponse {
        requests.add("$method $path" + if (query.isEmpty()) "" else query.joinToString("&", "?") { "${it.name}=${it.value}" })
        return requestImpl(method, path, bodyJson)
    }
}
