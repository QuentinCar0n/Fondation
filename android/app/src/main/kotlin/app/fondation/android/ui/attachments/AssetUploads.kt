package app.fondation.android.ui.attachments

import app.fondation.android.data.FondationRepository
import app.fondation.android.data.long
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.QueryItem
import uniffi.fondation_client_core.RequestBody
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.Transfer
import uniffi.fondation_client_core.TransferObserver
import uniffi.fondation_client_core.TransferPhase
import uniffi.fondation_client_core.TurnAttachment

/** Sends a file to the machine, which answers the reference a message carries. */
fun interface AssetUploads {
    /** Null when the machine did not take it: no answer, a refusal, or an answer that cannot be read. */
    suspend fun upload(file: LocalFile, onProgress: (Float) -> Unit): TurnAttachment?
}

class CoreAssetUploads(private val repo: FondationRepository) : AssetUploads {
    override suspend fun upload(file: LocalFile, onProgress: (Float) -> Unit): TurnAttachment? {
        val transfer = Transfer(object : TransferObserver {
            override fun onProgress(phase: TransferPhase, done: ULong, total: ULong?) {
                if (phase == TransferPhase.SENDING && total != null && total > 0uL) onProgress((done.toDouble() / total.toDouble()).toFloat())
            }
        })
        val query = listOf(QueryItem("filename", file.name), QueryItem("mime", file.mime))
        val answer = repo.call {
            requestBytes(RequestMethod.POST, "/api/assets", query, RequestBody.File("application/octet-stream", file.file.absolutePath), BytesOptions(anyStatus = true), transfer)
        }.getOrNull() ?: return null
        return if (answer.status.toInt() in 200..299) assetRef(answer.data?.decodeToString()) else null
    }
}

internal fun assetRef(json: String?): TurnAttachment? {
    val o = parseObject(json) ?: return null
    return TurnAttachment(
        o.string("hash_blake3")?.ifEmpty { null } ?: return null, o.string("filename") ?: return null, o.string("mime") ?: return null, (o.long("size_bytes") ?: return null).toULong(),
    )
}
