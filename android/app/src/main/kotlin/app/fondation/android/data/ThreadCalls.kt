package app.fondation.android.data

import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.BytesResponse
import uniffi.fondation_client_core.FondationClient
import uniffi.fondation_client_core.QueryItem
import uniffi.fondation_client_core.RequestBody
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.ThreadPageView
import uniffi.fondation_client_core.TimelineFeed
import uniffi.fondation_client_core.TimelineModel
import uniffi.fondation_client_core.Transfer

/** The calls of the core behind a thread on screen. */
interface ThreadCalls {
    /** Brings [model] up to date with an open thread: [TimelineModel.update] then gives what moved. */
    fun feedTimeline(threadId: String, model: TimelineModel): TimelineFeed
    fun threadPage(threadId: String): ThreadPageView?
    suspend fun loadEarlier(threadId: String): Boolean
    suspend fun loadGap(threadId: String, itemId: String)
    suspend fun loadAround(threadId: String, ordinal: ULong)
    suspend fun requestBytes(
        method: RequestMethod, path: String, query: List<QueryItem>, body: RequestBody?, options: BytesOptions, transfer: Transfer?,
    ): BytesResponse
}

class UniffiThreadCalls(private val client: FondationClient) : ThreadCalls {
    override fun feedTimeline(threadId: String, model: TimelineModel) = client.feedTimeline(threadId, model)
    override fun threadPage(threadId: String) = client.threadPage(threadId)
    override suspend fun loadEarlier(threadId: String) = client.loadEarlier(threadId)
    override suspend fun loadGap(threadId: String, itemId: String) = client.loadGap(threadId, itemId)
    override suspend fun loadAround(threadId: String, ordinal: ULong) = client.loadAround(threadId, ordinal)
    override suspend fun requestBytes(
        method: RequestMethod, path: String, query: List<QueryItem>, body: RequestBody?, options: BytesOptions, transfer: Transfer?,
    ) = client.requestBytes(method, path, query, body, options, transfer)
}
