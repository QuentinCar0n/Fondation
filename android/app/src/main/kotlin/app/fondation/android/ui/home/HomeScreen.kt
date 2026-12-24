package app.fondation.android.ui.home

import android.content.Context
import android.provider.Settings
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.UiError
import app.fondation.android.data.userText
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.Greeting
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.pairing.ConnectionChip
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.Composer
import java.time.LocalDateTime
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.greetingFirstName
import uniffi.fondation_client_core.newChatGreeting

/**
 * New chat. [root]: the first page of Chats, which holds the shell's choice of project and its
 * keyboard; else a draft pushed over the stack, with a Back button.
 */
@Composable
fun HomeScreen(viewModel: HomeViewModel, graph: AppGraph, navigator: Navigator, modifier: Modifier = Modifier, root: Boolean = false, projectId: String? = null) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val shellState by navigator.shell.state.collectAsStateWithLifecycle()
    val account by graph.account.state.collectAsStateWithLifecycle()
    val place by graph.newChat.state.collectAsStateWithLifecycle()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val keyboard = LocalSoftwareKeyboardController.current
    val tablet = LocalTablet.current
    val focus = remember { FocusRequester() }
    LaunchedEffect(viewModel, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            launch { graph.newChat.follow() }
            viewModel.openThread.collect { navigator.shell.replaceTop(it, firstMessage = true) }
        }
    }
    if (root) {
        // A fresh draft takes the project the shell chose. A text already typed stays, with its project.
        LaunchedEffect(shellState.homeGeneration, shellState.homeProject) { viewModel.freshDraft(shellState.homeProject) }
        LaunchedEffect(shellState.focusHome) {
            if (!shellState.focusHome) return@LaunchedEffect
            runCatching { focus.requestFocus() }
            keyboard?.show()
            navigator.shell.homeFocused()
        }
    }
    // Only the draft it was opened for: the root is still on screen while the draft slides in.
    if (!root) LaunchedEffect(shellState.insert) {
        navigator.shell.takeInsert(null, projectId)?.let { viewModel.insert(it) }
    }
    val typing = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    val landing = root && !tablet
    val pick: (String?) -> Unit = { viewModel.onProject(it); navigator.shell.setHomeProject(it) }
    val branches = remember(place) { place.branches() }
    val waits = when {
        place.clone != null -> R.string.home_wait_clone
        branches.needsBranch -> R.string.home_wait_branch
        else -> null
    }
    FondationPage(
        modifier,
        onBack = if (root) null else navigator::back,
        leading = { if (landing) LandingButton(account) { navigator.shell.setListOpen(true) } },
        actions = {
            if (!tablet && state.projects.isNotEmpty()) ProjectButton(state.project, state.projects, pick)
            if (tablet && root) {
                val settings = stringResource(R.string.settings)
                val hint = stringResource(R.string.home_opens_settings)
                Box(Modifier.size(Dimens.roundButton).pressable({ navigator.shell.openSettings() }, label = hint).semantics(mergeDescendants = true) { contentDescription = settings }, Alignment.Center) { AccountPicture(account, 34) }
            }
        },
        underHeader = { ConnectionChip(graph, navigator) },
        bottom = {
            Column(Modifier.widthIn(max = if (tablet) 736.dp else Dp.Unspecified).fillMaxWidth(), Arrangement.spacedBy(4.dp), Alignment.CenterHorizontally) {
                place.clone?.let { b -> CloneCard(b, { graph.launch { newChat.act(it) } }, Modifier.padding(horizontal = 12.dp, vertical = 4.dp)) }
                state.notice?.let { Text(it, Modifier.padding(horizontal = 24.dp), style = Type.scaled(13), color = Fondation.colors.muted) }
                state.error?.let { Text(errorText(it), Modifier.padding(horizontal = 24.dp).semantics { liveRegion = LiveRegionMode.Assertive }, style = Type.scaled(13), color = Fondation.colors.danger) }
                val few = LocalDensity.current.fontScale >= 1.6f
                if (landing) AnimatedVisibility(!typing && state.recents.isNotEmpty(), enter = fadeIn(), exit = fadeOut()) {
                    RecentChats(if (few) state.recents.take(3) else state.recents, navigator::openThread, Modifier.padding(bottom = 6.dp))
                } else state.goOn?.let { ContinueLine(it, { navigator.openThread(it.threadId) }) }
                if (state.queued) Text(stringResource(R.string.unsent_waits), Modifier.padding(horizontal = 24.dp).semantics { liveRegion = LiveRegionMode.Polite }, style = Type.scaled(13), color = Fondation.colors.muted)
                waits?.let { Text(stringResource(it), Modifier.padding(horizontal = 24.dp), style = Type.scaled(13), color = Fondation.colors.muted) }
                Composer(
                    state.draft, state.sending, running = false, viewModel::onDraft, viewModel::send, onStop = {}, canSend = waits == null, focus = focus,
                    leading = { PlaceMenu(graph, place, branches.label, navigator) },
                )
                if (tablet) PlaceRow(graph, state, place, branches.label, navigator, pick)
            }
        },
    ) { padding ->
        val context = LocalContext.current
        val name = account.name
        val text = remember(name) { greeting(context, name) }
        // A little above the middle when no keyboard takes the lower half.
        Box(Modifier.fillMaxSize().padding(padding).padding(bottom = if (typing) 0.dp else 56.dp), Alignment.Center) {
            if (place.switching != null) Text(stringResource(R.string.home_switching), style = Type.scaled(16), color = Fondation.colors.muted) else Greeting(text, typing)
        }
    }
    // The sheet of the branches says it itself.
    if (shellState.sheets.none { it.first() is Route.BranchPicker }) place.failure?.let { InfoAlert(stringResource(R.string.home_switch_failed), it, graph.newChat::failureSeen) }
    if (state.notQueued) InfoAlert(stringResource(R.string.unsent_not_saved), stringResource(R.string.unsent_not_saved_detail), viewModel::notQueuedSeen)
    state.startFailure?.let { InfoAlert(stringResource(R.string.start_without_project_failed), it, viewModel::startFailureSeen) }
    place.cloneFailure?.let { (what, why) ->
        val title = when (what) { CloneAct.Cancel -> R.string.home_cancel_clone_failed; CloneAct.Retry -> R.string.home_retry_clone_failed; CloneAct.Remove -> R.string.home_remove_project_failed }
        InfoAlert(stringResource(title), why, graph.newChat::cloneFailureSeen)
    }
}

private fun greeting(context: Context, name: String?): String {
    val now = LocalDateTime.now()
    val device = Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME).orEmpty()
    return newChatGreeting(now.dayOfYear.toUInt(), now.hour.toUInt(), greetingFirstName(name, device))
}

private fun errorText(e: UiError): String = when (e) {
    UiError.Network -> "Could not reach your computer. Try again."
    UiError.Unauthorized, UiError.Revoked -> "This device is no longer allowed. Pair it again."
    is UiError.Server -> "The server answered an error (${e.code}). ${e.detail}"
    is UiError.Other -> e.userText()
    else -> "Something went wrong. Try again."
}
