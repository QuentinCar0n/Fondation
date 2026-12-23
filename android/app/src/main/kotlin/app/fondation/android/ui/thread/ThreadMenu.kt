package app.fondation.android.ui.thread

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.registry.AreaBuilder
import app.fondation.android.ui.registry.ThreadMenuSection
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.thread.rows.symbolOf
import uniffi.fondation_client_core.CoordinatorThread
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.canSwitchCoordinator
import uniffi.fondation_client_core.coordinatorTitle
import uniffi.fondation_client_core.coordinatorUnavailableReason
import uniffi.fondation_client_core.permissionMode

/** The dialogs of the menu. One at a time, on the screen of its thread. */
class MenuDialogs {
    var rename by mutableStateOf<String?>(null)
    var delete by mutableStateOf<String?>(null)
}

private val Modes = listOf("supervised", "auto_accept_edits", "full_access")

/** Rename, Pin, Share, Model, Autonomy and Coordinator Mode; then Computers, Copy Link, Archive and Delete. */
internal fun AreaBuilder.threadMenu() {
    threadMenu(ThreadMenuSection.Top, "thread", order = 0) { nameEntries() + settingsEntries() }
    threadMenu(ThreadMenuSection.Bottom, "thread", order = 1000) { bottomEntries() }
}

@Composable
private fun ThreadScope.nameEntries(): List<ThreadMenuEntry> {
    val t = state.thread ?: return emptyList()
    return listOf(
        ThreadMenuEntry(stringResource(R.string.rename), Sym.Edit) { dialogs.rename = t.title },
        ThreadMenuEntry(stringResource(if (t.pinned) R.string.unpin else R.string.pin), if (t.pinned) Sym.Unpin else Sym.Pin) { commands.pin(!t.pinned) },
        ThreadMenuEntry(stringResource(R.string.share), Sym.Share) { navigator.open(Route.GuestShare(t.id)) },
    )
}

@Composable
private fun ThreadScope.settingsEntries(): List<ThreadMenuEntry> {
    val t = state.thread
    val model = catalog.models.firstOrNull { it.modelId == t?.modelId && it.instanceId == t?.providerInstanceId }?.label ?: t?.modelId
    val mode = permissionMode(state.runtimeMode)
    val out = mutableListOf(
        ThreadMenuEntry(stringResource(R.string.model_menu), Sym.Bot, model) { navigator.open(Route.ThreadSettings(threadId)) },
        ThreadMenuEntry(
            stringResource(R.string.autonomy), Sym.ShieldCheck, if (mode.mode in Modes) mode.title else stringResource(R.string.autonomy_auto),
            choices = Modes.map { raw -> permissionMode(raw).let { m -> ThreadMenuEntry(m.title, symbolOf(m.symbol, Sym.ShieldCheck), checked = m.mode == mode.mode) { setRuntimeMode(m.mode) } } },
        ),
    )
    val coordinator = t?.coordinator()
    if (coordinator != null && canSwitchCoordinator(coordinator)) {
        val reason = coordinatorUnavailableReason(coordinator, catalog.all)
        out += ThreadMenuEntry(coordinatorTitle(), Sym.Agents, reason, enabled = reason == null, checked = coordinator.isCoordinator) { commands.coordinator(!coordinator.isCoordinator) }
    }
    return out
}

private fun ThreadView.coordinator() = CoordinatorThread(id, providerInstanceId, parentThreadId, linkOrigin, isSideChat, isCoordinator = mode == "coordinator")

@Composable
private fun ThreadScope.bottomEntries(): List<ThreadMenuEntry> {
    val t = state.thread ?: return emptyList()
    val copy = rememberCopy(stringResource(R.string.link_copied))
    return listOf(
        ThreadMenuEntry(stringResource(R.string.title_computers), Sym.Computer) { navigator.open(Route.Environments) },
        ThreadMenuEntry(stringResource(R.string.copy_link), Sym.Link) { copy("fondation://thread/${t.id}") },
        ThreadMenuEntry(stringResource(R.string.archive), Sym.Archive, enabled = !state.running) { commands.archive() },
        ThreadMenuEntry(stringResource(R.string.delete), Sym.Delete, destructive = true) { dialogs.delete = t.title },
    )
}
