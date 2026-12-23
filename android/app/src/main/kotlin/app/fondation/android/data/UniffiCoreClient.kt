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
    override fun accountDevicePending() = client.accountDevicePending()
    override fun accountApprovalCode() = client.accountApprovalCode()
    override suspend fun putKv(key: String, valueJson: String) = client.putKv(key, valueJson)
    override suspend fun request(method: RequestMethod, path: String, query: List<QueryItem>, bodyJson: String?, options: RequestOptions) =
        client.request(method, path, query, bodyJson, options)
}
