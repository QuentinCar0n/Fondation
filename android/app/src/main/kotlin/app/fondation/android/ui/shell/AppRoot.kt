package app.fondation.android.ui.shell

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.LocalToasts
import app.fondation.android.ui.components.ToastAction
import app.fondation.android.ui.components.ToastHost
import app.fondation.android.ui.registry.AreaRegistry
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.theme.Fondation
import kotlinx.coroutines.flow.first
import uniffi.fondation_client_core.AppLink
import uniffi.fondation_client_core.DaemonFit
import uniffi.fondation_client_core.daemonFit

/** Pairing first, then the shell; and between them what comes from outside the app. */
@Composable
fun AppRoot(viewModel: ShellViewModel, graph: AppGraph, settings: SettingsStore, areas: AreaRegistry, request: AppRequest?, onRequestDone: () -> Unit) {
    val gate by graph.gate.state.collectAsStateWithLifecycle()
    val shell = viewModel.shell
    var missing by remember { mutableStateOf<AppLink.Prompt?>(null) }
    // A pairing link given before the first pairing fills the field of the first screen.
    var pairLink by rememberSaveable { mutableStateOf<String?>(null) }
    LaunchedEffect(request, gate) {
        val r = request ?: return@LaunchedEffect
        if (gate == Gate.Loading) return@LaunchedEffect
        // The end of a sign-in this app started, before the first pairing too.
        if (r is AppRequest.Link && r.link == AppLink.SignIn) { graph.account.handleLink(r.raw); return@LaunchedEffect onRequestDone() }
        if (r is AppRequest.Link && r.link == AppLink.Pair) {
            if (gate == Gate.Open) shell.openFromOutside(Route.Pairing(r.raw)) else pairLink = r.raw
        } else if (gate == Gate.Open) handle(r, graph, viewModel) { missing = it } else if (r is AppRequest.Share) graph.share.put(r.share)
        onRequestDone()
    }
    Notices(viewModel, graph, settings)
    app.fondation.android.ui.pairing.FollowAccount(graph)
    when (val g = gate) {
        Gate.Loading -> Box(Modifier.fillMaxSize().background(Fondation.colors.screen))
        Gate.Open -> CompositionLocalProvider(LocalIncompatibility provides incompatibility(graph)) { AppShell(shell, graph, areas, viewModel.toasts) }
        is Gate.Pairing, Gate.Welcome -> CompositionLocalProvider(LocalAreas provides areas, LocalGraph provides graph, LocalShell provides shell, LocalToasts provides viewModel.toasts) {
            val navigator = remember(shell) { StackNavigator(shell, StackId.Chats) }
            Box(Modifier.fillMaxSize()) {
                RouteContent(if (g == Gate.Welcome && pairLink == null) Route.Welcome else Route.Pairing(pairLink), navigator)
                ToastHost()
            }
        }
    }
    missing?.let { prompt ->
        FondationAlert(
            stringResource(R.string.missing_repository, prompt.repository.orEmpty()), null, { missing = null },
            buildList {
                if (prompt.prompt.isNotEmpty()) add(AlertButton(stringResource(R.string.use_without_project)) { openPrompt(prompt, null, viewModel) })
                add(AlertButton(stringResource(R.string.clone)) { shell.openFromOutside(Route.AddProject) })
            },
            cancel = stringResource(R.string.cancel),
        )
    }
}

/** Says which side to update while the machine and the app cannot work together. */
@Composable
private fun incompatibility(graph: AppGraph): Incompatibility? {
    val shell by graph.repository.shell.collectAsStateWithLifecycle()
    val machine = shell?.environment ?: return null
    val name = machine.name.ifBlank { stringResource(R.string.the_mac) }
    return when (daemonFit(machine.protocolVersion.toUShort(), machine.minProtocolVersion.toUShort())) {
        DaemonFit.DAEMON_TOO_OLD -> Incompatibility(stringResource(R.string.update_machine, name), stringResource(R.string.update_machine_detail, name, machine.daemonVersion))
        DaemonFit.APP_TOO_OLD -> Incompatibility(stringResource(R.string.update_app), stringResource(R.string.update_app_detail, name, machine.daemonVersion))
        DaemonFit.FITS, DaemonFit.DIFFERS -> null
    }
}

private fun openPrompt(link: AppLink.Prompt, projectId: String?, viewModel: ShellViewModel, notice: String = PromptLinks.NOTICE) =
    viewModel.shell.openDraft(projectId, PendingInsert(null, projectId, link.prompt, notice))

/** Links in the order of the iPhone app: shortcuts and widgets, prompts, shares. Nothing is ever sent. */
private suspend fun handle(request: AppRequest, graph: AppGraph, viewModel: ShellViewModel, onMissingRepository: (AppLink.Prompt) -> Unit) {
    val shell = viewModel.shell
    when (request) {
        is AppRequest.OpenThread -> {
            if (request.hostId != null) {
                // A push names its machine: wait for the attach, and do not open a thread of another one.
                val machine = graph.repository.attached.first { it != null }.orEmpty()
                if (machine.startsWith("connect:") && graph.repository.attachedConnectMachine() != request.hostId) {
                    viewModel.toasts.info(graph.appContext.getString(R.string.notification_other_computer))
                    return
                }
            }
            shell.openFromOutside(Route.Thread(request.threadId))
        }
        is AppRequest.Share -> { graph.share.put(request.share); shell.compose() }
        is AppRequest.Unknown -> shell.openFromOutside(Route.NotFound(request.raw))
        is AppRequest.Link -> when (val link = request.link) {
            AppLink.NewChat -> shell.compose()
            AppLink.Usage -> shell.select(Tab.Usage)
            is AppLink.Thread -> shell.openFromOutside(Route.Thread(link.threadId))
            is AppLink.Widgets -> shell.openFromOutside(Route.Widgets(link.page))
            AppLink.Dictation -> shell.openFromOutside(Route.SavedDictations)
            is AppLink.Prompt -> {
                val links = PromptLinks(graph.daemon)
                val project = link.repository?.let { links.project(it, graph.repository.shell.value?.projects.orEmpty()) }
                if (link.repository != null && project == null) onMissingRepository(link)
                else openPrompt(link, project, viewModel, links.notice(link, project))
            }
            is AppLink.Share, AppLink.Pair, AppLink.SignIn -> Unit // Handled before.
        }
    }
}

/** Messages of the core, and approvals of a thread that is not on screen. */
@Composable
private fun Notices(viewModel: ShellViewModel, graph: AppGraph, settings: SettingsStore) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val context = LocalContext.current
    val toasts = viewModel.toasts
    LaunchedEffect(graph, lifecycle) { lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { graph.repository.notices.collect { toasts.info(it) } } }
    LaunchedEffect(settings, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { settings.failures.collect { toasts.failure(context.getString(R.string.setting_not_saved)) } }
    }
    LaunchedEffect(graph, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            graph.repository.approvals.collect { (threadId, _) ->
                if (viewModel.shell.state.value.openThread == threadId) return@collect
                toasts.info(
                    context.getString(R.string.approval_waits),
                    action = ToastAction(context.getString(R.string.open)) { viewModel.shell.openFromOutside(Route.Thread(threadId)) },
                )
            }
        }
    }
}
