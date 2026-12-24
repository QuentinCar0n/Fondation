package app.fondation.android

import app.fondation.android.data.AccountState
import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import uniffi.fondation_client_core.AccountHost
import uniffi.fondation_client_core.ConnectionLevel

/**
 * Opens a machine of the account by itself: the first one once this phone is approved and works with
 * none, and the same machine when its address on the local network stops answering.
 */
class ConnectFollower(private val graph: AppGraph) {
    suspend fun run() {
        graph.repository.hasRegisteredMachine().let { known -> if (known) graph.repository.chosen.first { it != null } }
        combine(graph.account.state, graph.repository.chosen, graph.presence.state) { account, chosen, presence ->
            val label = graph.machines.state.value.current?.label
            next(account, chosen, label, presence.level == ConnectionLevel.OFFLINE && presence.networkAvailable, graph.removedHosts)
        }.distinctUntilChanged { a, b -> a?.id == b?.id }.collectLatest { host -> host?.let { graph.useHost(it.id, it.name) } }
    }

    companion object {
        /** The machine to open now. [label]: name of the one in use. */
        fun next(account: AccountState, chosen: String?, label: String?, away: Boolean, removed: Set<String> = emptySet()): AccountHost? {
            val hosts = account.overview?.hosts.orEmpty().filter { it.id !in removed }
            if (!account.signedIn || !account.approved || hosts.isEmpty()) return null
            if (chosen == null) return hosts.firstOrNull { it.online } ?: hosts.first()
            if (!away || !chosen.startsWith(FondationRepository.LAN_PREFIX)) return null
            return hosts.firstOrNull { it.online && it.name == label }
        }
    }
}
