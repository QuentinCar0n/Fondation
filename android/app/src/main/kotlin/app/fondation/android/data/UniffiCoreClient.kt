package app.fondation.android.data

import uniffi.fondation_client_core.*

/** [CoreClient] that delegates to the native [FondationClient]. */
class UniffiCoreClient(private val client: FondationClient) : CoreClient, ThreadCalls by UniffiThreadCalls(client) {
    override fun connectionState() = client.connectionState()
    override suspend fun attach(baseUrl: String, apiToken: String?) = client.attach(baseUrl, apiToken)
    override suspend fun refreshShell() = client.refreshShell()
    override fun shell() = client.shell()
    override fun start() = client.start()
    override fun stop() = client.stop()
    override suspend fun pair(link: String) = client.pair(link)
    override suspend fun pairWithCode(address: String, code: String) = client.pairWithCode(address, code)
    override fun pairedMachines() = client.pairedMachines()
    override fun usePairedMachine(endpoint: String) = client.usePairedMachine(endpoint)
    override suspend fun movePairedMachine(from: String, to: String) = client.movePairedMachine(from, to)
    override fun forgetPairedMachine(endpoint: String) = client.forgetPairedMachine(endpoint)
    override suspend fun machineHealth(address: String) = client.machineHealth(address)
    override suspend fun resumePairing(requestId: String) = client.resumePairing(requestId)
    override suspend fun openThread(threadId: String) = client.openThread(threadId)
    override fun timeline(threadId: String) = client.timeline(threadId)
    override suspend fun sendMessage(threadId: String, text: String, options: SendOptions) =
        client.sendMessage(threadId, text, options)
    override suspend fun createThread(
        projectId: String,
        providerInstanceId: String,
        text: String,
        threadId: String?,
        options: SendOptions,
    ) = client.createThread(projectId, providerInstanceId, text, threadId, options)
    override suspend fun createThreadWith(new: NewThread) = client.createThreadWith(new)
    override suspend fun answerApproval(threadId: String, requestId: String, approve: Boolean) =
        client.answerApproval(threadId, requestId, approve)
    override suspend fun answerQuestion(threadId: String, requestId: String, text: String) =
        client.answerQuestion(threadId, requestId, text)
    override fun answers(state: DeviceState): AnswerQueue = CoreAnswerQueue(client, state)
    override fun outbox(state: DeviceState): TurnOutbox = CoreTurnOutbox(client, state)
    override suspend fun interrupt(threadId: String) = client.interrupt(threadId)
    override suspend fun accountRequestCode(serviceUrl: String, email: String) =
        client.accountRequestCode(serviceUrl, email)
    override suspend fun accountSignInWithCode(serviceUrl: String, email: String, code: String, deviceName: String?) =
        client.accountSignInWithCode(serviceUrl, email, code, deviceName)
    override suspend fun accountMachines() = client.accountMachines()
    override suspend fun attachViaConnect(machineId: String) = client.attachViaConnect(machineId)
    override suspend fun accountSignOut() = client.accountSignOut()
    override suspend fun registerPushToken(platform: PushPlatform, token: String, sandbox: Boolean) =
        client.registerPushToken(platform, token, sandbox)
    override fun accountDeviceId() = client.accountDeviceId()
    override fun accountSignedIn() = client.accountSignedIn()
    override suspend fun accountProviders(serviceUrl: String) = client.accountProviders(serviceUrl)
    override suspend fun accountSignInWithLink(serviceUrl: String, token: String, deviceName: String?) = client.accountSignInWithLink(serviceUrl, token, deviceName)
    override suspend fun accountSignInWithGithub(serviceUrl: String, code: String, deviceName: String?) = client.accountSignInWithGithub(serviceUrl, code, deviceName)
    override suspend fun accountOverview(deviceName: String?) = client.accountOverview(deviceName)
    override fun accountSnapshot() = client.accountSnapshot()
    override suspend fun accountChange(change: AccountChange) = when (change) {
        is AccountChange.ApproveDevice -> client.accountApproveDevice(change.id, change.code)
        is AccountChange.DenyDevice -> client.accountDenyDevice(change.id)
        is AccountChange.RevokeDevice -> client.accountRevokeDevice(change.id)
        is AccountChange.ApproveRequest -> client.accountApproveRequest(change.hostId, change.code)
        is AccountChange.RejectRequest -> client.accountRejectRequest(change.hostId)
        is AccountChange.LinkMachine -> client.accountLinkMachine(change.code)
        is AccountChange.Deregister -> client.accountDeregister(change.hostId)
    }
    override suspend fun accountFindLink(code: String) = client.accountFindLink(code)
    override suspend fun accountRequestBytes(method: RequestMethod, path: String, query: List<QueryItem>, body: RequestBody?, options: BytesOptions) =
        client.accountRequestBytes(method, path, query, body, options, null)
    override suspend fun launchHostApp(onStep: (HostLaunchStep, Int) -> Unit) = client.launchHostApp(object : HostLaunchObserver {
        override fun onStep(step: HostLaunchStep, elapsedS: UInt) = onStep(step, elapsedS.toInt())
    })
    override fun accountDevicePending() = client.accountDevicePending()
    override fun accountApprovalCode() = client.accountApprovalCode()
    override suspend fun putKv(key: String, valueJson: String) = client.putKv(key, valueJson)
    override fun markThreadVisited(threadId: String) = client.markThreadVisited(threadId)
    override fun markThreadUnread(threadId: String) = client.markThreadUnread(threadId)
    override suspend fun request(method: RequestMethod, path: String, query: List<QueryItem>, bodyJson: String?, options: RequestOptions) =
        client.request(method, path, query, bodyJson, options)
}
