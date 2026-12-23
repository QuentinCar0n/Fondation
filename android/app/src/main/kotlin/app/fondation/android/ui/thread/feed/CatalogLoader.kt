package app.fondation.android.ui.thread.feed

import app.fondation.android.data.DaemonApi
import app.fondation.android.data.LenientJson
import app.fondation.android.data.objects
import app.fondation.android.data.orEmpty
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import uniffi.fondation_client_core.MarkdownModel
import uniffi.fondation_client_core.TimelineProvider
import uniffi.fondation_client_core.TimelineProviderModel
import uniffi.fondation_client_core.providerAccounts
import uniffi.fondation_client_core.providerList

/** Reads the accounts, the skills of a project and the rights of this device. What does not answer keeps its last value. */
class CatalogLoader(private val api: DaemonApi) {
    suspend fun load(before: ThreadCatalog, projectId: String?): ThreadCatalog {
        var next = before
        api.get("/api/providers").getOrNull()?.takeIf { it.ok }?.let { next = next.withProviders(it.body) }
        api.get("/api/accounts").getOrNull()?.takeIf { it.ok }?.let { answer -> runCatching { providerAccounts(answer.body) }.getOrNull()?.let { next = next.copy(accounts = it) } }
        projectId?.let { id ->
            api.get("/api/composer/catalog", mapOf("project_id" to id)).getOrNull()?.takeIf { it.ok }?.let { next = next.withSkills(it.body) }
        }
        // An older machine has no such route: every right is then assumed, as on the iPhone.
        api.get("/api/connection/scopes").getOrNull()?.takeIf { it.ok }?.let { next = next.withScopes(it.body) }
        return next
    }
}

internal fun ThreadCatalog.withProviders(json: String): ThreadCatalog {
    val list = runCatching { LenientJson.parseToJsonElement(json) }.getOrNull().orEmpty().mapNotNull { it as? JsonObject }
    if (list.isEmpty()) return this
    val providers = list.mapNotNull { p ->
        val id = p.string("instance_id") ?: return@mapNotNull null
        TimelineProvider(
            instanceId = id, label = p.string("label") ?: id, driverKind = p.string("driver_kind").orEmpty(), hasColor = !p.string("accent_color").isNullOrEmpty(),
            models = p.objects("models").mapNotNull { m -> m.string("id")?.let { TimelineProviderModel(it, m.string("label") ?: it) } },
        )
    }
    return copy(all = providerList(json).orEmpty(), providers = providers, models = providers.flatMap { p -> p.models.map { MarkdownModel(p.instanceId, p.label, it.id, it.label) } })
}

internal fun ThreadCatalog.withSkills(json: String): ThreadCatalog {
    val body = parseObject(json) ?: return this
    return copy(skills = body.objects("skills").mapNotNull { s -> s.string("name")?.let { SkillInfo(it, s.string("description").orEmpty(), s.string("path").orEmpty()) } })
}

internal fun ThreadCatalog.withScopes(json: String): ThreadCatalog {
    val scopes = parseObject(json)?.get("scopes").orEmpty().mapNotNullTo(HashSet()) { (it as? JsonPrimitive)?.contentOrNull }
    if (scopes.isEmpty()) return this
    return copy(canOperate = "orchestration:operate" in scopes, canReadFiles = "filesystem:read" in scopes)
}
