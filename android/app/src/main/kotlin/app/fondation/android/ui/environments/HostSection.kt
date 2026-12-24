package app.fondation.android.ui.environments

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.HostControl
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.InlineNotice
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.pairing.Section
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.rememberHaptics
import uniffi.fondation_client_core.RelaunchStep
import uniffi.fondation_client_core.RelaunchTarget
import uniffi.fondation_client_core.RelaunchView

/** "Computer": whether its app runs, and starting the app or the service again. */
@Composable
fun HostSection(host: HostControl, machine: String, connected: Boolean) {
    val state by host.state.collectAsStateWithLifecycle()
    val haptics = rememberHaptics()
    var asking by remember { mutableStateOf<RelaunchTarget?>(null) }
    val step = state.relaunch?.step
    LaunchedEffect(step) { when (step) { is RelaunchStep.Done -> haptics.play(HapticLevel.Success); is RelaunchStep.Failed -> haptics.play(HapticLevel.Error); else -> Unit } }
    Section(stringResource(R.string.host_mac), stringResource(R.string.host_footer)) {
        val status = state.status
        val detail = stringResource(
            when {
                status == null -> if (connected) R.string.host_checking else R.string.host_unreachable
                status.appRunning -> R.string.host_running
                else -> R.string.host_not_running
            },
        )
        val closed = stringResource(R.string.host_app_closed_spoken)
        ListRow(
            stringResource(R.string.host_app), if (state.appClosed) Modifier.semantics { contentDescription = closed } else Modifier, symbol = Sym.Window, value = detail,
            trailing = if (state.appClosed && !state.running) ({ LinkButton(stringResource(R.string.host_open), { host.relaunch(RelaunchTarget.APP) }, size = 16) }) else null,
        )
        RowSeparator(inset = 56)
        ListRow(stringResource(R.string.host_relaunch), detail = stringResource(R.string.host_relaunch_detail), symbol = Sym.Refresh, chevron = true, enabled = !state.running, onClick = { asking = RelaunchTarget.APP })
        RowSeparator(inset = 56)
        ListRow(stringResource(R.string.host_restart), detail = stringResource(R.string.host_restart_detail), symbol = Sym.Sync, chevron = true, enabled = !state.running, onClick = { asking = RelaunchTarget.DAEMON })
        state.relaunch?.takeIf { it.step != RelaunchStep.Idle }?.let { view ->
            RowSeparator(inset = 56)
            val (label, more) = relaunchText(view, machine)
            ListRow(
                label, detail = more,
                symbol = when (view.step) { is RelaunchStep.Done -> Sym.CheckCircle; is RelaunchStep.Failed -> Sym.Warning; else -> Sym.Timer },
                trailing = { if (view.running) Spinner(size = 16) else LinkButton(stringResource(R.string.ok), host::relaunchSeen, size = 16) },
            )
        }
    }
    asking?.let { target ->
        val app = target == RelaunchTarget.APP
        FondationAlert(
            if (app) stringResource(R.string.host_relaunch_title, machine) else stringResource(R.string.host_restart_title),
            if (app) stringResource(R.string.host_relaunch_message) else stringResource(R.string.host_restart_message, machine), { asking = null },
            listOf(AlertButton(stringResource(if (app) R.string.host_relaunch_action else R.string.host_restart_action), destructive = !app) { host.relaunch(target) }), stringResource(R.string.cancel),
        )
    }
}

@Composable
private fun relaunchText(v: RelaunchView, machine: String): Pair<String, String?> {
    val app = v.target == RelaunchTarget.APP
    val seconds = v.elapsedS.toInt().takeIf { it > 0 }?.let { stringResource(R.string.env_seconds, it) }
    return when (val s = v.step) {
        RelaunchStep.Idle -> "" to null
        RelaunchStep.Requesting -> stringResource(R.string.host_asking, machine) to null
        RelaunchStep.Quitting -> stringResource(R.string.host_quitting) to seconds
        RelaunchStep.ForceKilling -> stringResource(R.string.host_killing) to stringResource(R.string.host_killing_detail)
        RelaunchStep.Opening -> stringResource(R.string.env_opening) to seconds
        RelaunchStep.WaitingForApp -> stringResource(R.string.env_waiting_app) to seconds
        RelaunchStep.RestartingService -> stringResource(R.string.host_restarting) to seconds
        RelaunchStep.Reconnecting -> stringResource(R.string.host_reconnecting, machine) to seconds
        is RelaunchStep.Done -> if (app) stringResource(R.string.host_relaunched, machine) to (if (s.forced) stringResource(R.string.host_killed) else null)
        else stringResource(R.string.host_restarted) to stringResource(R.string.host_restarted_detail, machine)
        is RelaunchStep.Failed -> stringResource(if (app) R.string.host_relaunch_failed else R.string.host_restart_failed) to s.text
    }
}

/** The same section on its own, from the connection chip. */
@Composable
fun HostActionsSheet(graph: AppGraph, onClose: () -> Unit) {
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val name = book.current?.label.orEmpty()
    LaunchedEffect(book.connected) { graph.host.refresh() }
    Column(Modifier.fillMaxSize()) {
        SheetHeader(name, trailing = { LinkButton(stringResource(R.string.done), onClose, color = Fondation.colors.fg) })
        Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().align(Alignment.CenterHorizontally).verticalScroll(rememberScrollState()).padding(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 24.dp), Arrangement.spacedBy(20.dp)) {
            if (!book.connected) InlineNotice(stringResource(R.string.host_silent, name))
            HostSection(graph.host, name, book.connected)
        }
    }
}
