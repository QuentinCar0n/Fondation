package app.fondation.android.ui.composer

import app.fondation.android.data.DaemonApi
import app.fondation.android.data.LenientJson
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import uniffi.fondation_client_core.ComposerCatalog
import uniffi.fondation_client_core.ComposerMachine
import uniffi.fondation_client_core.ComposerPullRequest
import uniffi.fondation_client_core.PhoneModel
import uniffi.fondation_client_core.ProjectPathEntry
import uniffi.fondation_client_core.ProviderAccount
import uniffi.fondation_client_core.ProviderInfo
import uniffi.fondation_client_core.actionFailureText
import uniffi.fondation_client_core.composerCatalog
import uniffi.fondation_client_core.composerPullRequests
import uniffi.fondation_client_core.followUpSetting
import uniffi.fondation_client_core.phoneModels
import uniffi.fondation_client_core.projectPathEntries
import uniffi.fondation_client_core.providerAccounts
import uniffi.fondation_client_core.providerList

/** What the machine offers to the composers. */
data class MachineChoices(
    val providers: List<ProviderInfo> = emptyList(),
    val models: List<PhoneModel> = emptyList(),
    val accounts: List<ProviderAccount> = emptyList(),
    /** By instance id. */
    val marks: Map<String, AccountMark> = emptyMap(),
    /** `auto`, `ask`, `queue` or `steer`: shared with the other apps of the machine. */
    val followUp: String = "auto",
    val organization: String? = null,
    /** The highest mode the organization allows. */
    val ceiling: String? = null,
    val machines: List<ComposerMachine> = emptyList(),
)

/** Reads them. What does not answer keeps its last value. */
class MachineCatalog(private val api: DaemonApi) {
    private val _choices = MutableStateFlow(MachineChoices())
    val choices: StateFlow<MachineChoices> = _choices.asStateFlow()
    private val catalogs = ConcurrentHashMap<String, ComposerCatalog>()

    suspend fun load() {
        loadModels()
        body("/api/accounts")?.let { b -> runCatching { providerAccounts(b) }.getOrNull()?.let { a -> _choices.update { it.copy(accounts = a) } } }
        body("/api/settings")?.let { b -> _choices.update { it.copy(followUp = followUpSetting(parseObject(b)?.string("follow_up_mode"))) } }
        val policy = api.get("/api/managed-policy").getOrNull()
        if (policy != null) {
            val o = parseObject(policy.body.takeIf { policy.status == 200 })
            _choices.update { it.copy(organization = o?.string("organization"), ceiling = (o?.get("limits") as? JsonObject)?.string("maxRuntimeMode")) }
        }
        body("/api/peers")?.let { b -> _choices.update { c -> c.copy(machines = objects(b).mapNotNull { p -> p.string("environment_id")?.let { ComposerMachine(it, p.string("name") ?: it) } }) } }
    }

    /** Null once the list is fresh, else why it is not. */
    suspend fun loadModels(refresh: Boolean = false): String? {
        // An older machine has no such route: its list is then read as it is.
        if (refresh) api.post("/api/providers/refresh")
        val answer = api.get("/api/providers").getOrNull()
        val models = answer?.takeIf { it.ok }?.let { phoneModels(it.body) } ?: return actionFailureText((answer?.status ?: 0).toUShort(), answer?.body.orEmpty())
        val providers = providerList(answer.body).orEmpty()
        KnownBrands.register(providers)
        val marks = objects(answer.body).mapNotNull { p ->
            val id = p.string("instance_id") ?: return@mapNotNull null
            val look = p["appearance"] as? JsonObject ?: p
            AccountMark(id, p.string("label") ?: id, p.string("driver_kind").orEmpty(), look.string("accent_color"), look.string("badge_label"), look.string("font_design"), look.string("font_weight") == "bold")
        }
        _choices.update { it.copy(providers = providers, models = models, marks = marks.associateBy { m -> m.instanceId }) }
        return null
    }

    /** Skills and commands of a project, read once. Null: not read. */
    suspend fun catalog(projectId: String): ComposerCatalog? = catalogs[projectId]
        ?: api.get("/api/composer/catalog", mapOf("project_id" to projectId)).getOrNull()?.takeIf { it.ok }?.let { composerCatalog(it.body) }?.also { catalogs[projectId] = it }

    suspend fun paths(projectId: String, query: String): List<ProjectPathEntry>? =
        api.get("/api/projects/$projectId/paths", mapOf("q" to query, "limit" to "80")).getOrNull()?.takeIf { it.ok }?.let { projectPathEntries(it.body) }

    suspend fun pullRequests(projectId: String): List<ComposerPullRequest>? =
        api.get("/api/projects/$projectId/prs").getOrNull()?.takeIf { it.ok }?.let { composerPullRequests(it.body) }

    private suspend fun body(path: String): String? = api.get(path).getOrNull()?.takeIf { it.ok }?.body
    private fun objects(json: String): List<JsonObject> = (runCatching { LenientJson.parseToJsonElement(json) }.getOrNull() as? JsonArray).orEmpty().mapNotNull { it as? JsonObject }
}
