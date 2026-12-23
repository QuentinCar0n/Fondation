package app.fondation.android.ui.approvals

import app.fondation.android.R
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.LenientJson
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.thread.UiText
import kotlinx.coroutines.delay
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.LinkMachine
import uniffi.fondation_client_core.linkDestination
import uniffi.fondation_client_core.parsePairingLink

/** Links this environment to another machine, with a pairing link made there. */
class LinkMachines(private val api: DaemonApi, private val now: () -> Long = System::currentTimeMillis) {
    suspend fun linked(): List<LinkMachine> {
        val body = api.get("/api/peers").getOrNull()?.takeIf { it.ok }?.body ?: return emptyList()
        val list = runCatching { LenientJson.parseToJsonElement(body) as? JsonArray }.getOrNull().orEmpty()
        return list.mapNotNull { it as? JsonObject }.mapNotNull { p -> p.string("environment_id")?.let { LinkMachine(it, p.string("name")?.ifBlank { null } ?: it, true) } }
    }

    /**
     * Null once the link is saved, else why it is not. The machine redeems the secret itself; when
     * the other one asks its user to approve, [onCode] gets the code to compare and this waits.
     */
    suspend fun link(pairingLink: String, address: String?, access: String, onCode: (String) -> Unit = {}): UiText? {
        val info = parsePairingLink(pairingLink) ?: return UiText.of(R.string.link_needs_whole_code)
        val endpoint = address?.trim()?.ifEmpty { null } ?: info.endpoint
        val secret = pairingLink.trim().substringAfter('#').removePrefix("secret=")
        var request: String? = null
        val until = now() + 300_000
        while (true) {
            val body = buildJsonObject {
                put("environment_id", info.environmentId); put("name", linkDestination(endpoint)); put("endpoint", endpoint); put("host_pubkey_b64", info.publicKey.orEmpty())
                put("status", "paired"); put("linked_at_ms", now()); put("access", access); put("pairing_secret", secret)
                request?.let { put("request_id", it) }
            }
            val answer = api.post("/api/peers", body.toString()).getOrNull() ?: return UiText.of(R.string.link_failed)
            val said = parseObject(answer.body)
            if (answer.status == 202) {
                request = said?.string("request_id") ?: return UiText.of(R.string.link_failed)
                said.string("verification_code")?.let(onCode)
                if (now() >= until) return UiText.of(R.string.link_not_approved)
                delay(3_000)
                continue
            }
            return when {
                !answer.ok -> UiText.of(R.string.link_failed)
                said?.string("credential") == "refused" -> said.string("detail")?.ifBlank { null }?.let { UiText.Raw(it) } ?: UiText.of(R.string.link_refused)
                else -> null
            }
        }
    }
}
