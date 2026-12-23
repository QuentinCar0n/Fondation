package app.fondation.android.ui.home

import android.content.Context
import android.provider.Settings
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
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
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.R
import app.fondation.android.data.UiError
import app.fondation.android.data.userText
import app.fondation.android.ui.components.AccountBubble
import app.fondation.android.ui.components.CapsuleTone
import app.fondation.android.ui.components.Chip
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.Greeting
import app.fondation.android.ui.components.StatusCapsule
import app.fondation.android.ui.components.glass
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.Composer
import java.time.LocalDateTime
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.greetingFirstName
import uniffi.fondation_client_core.newChatGreeting

/**
 * New chat. [root]: the first page of Chats, which holds the shell's choice of project and its
 * keyboard; else a draft pushed over the stack, with a Back button.
 */
@Composable
fun HomeScreen(viewModel: HomeViewModel, navigator: Navigator, modifier: Modifier = Modifier, root: Boolean = false, projectId: String? = null) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val connection by viewModel.connection.collectAsStateWithLifecycle()
    val shellState by navigator.shell.state.collectAsStateWithLifecycle()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val keyboard = LocalSoftwareKeyboardController.current
    val focus = remember { FocusRequester() }
    LaunchedEffect(viewModel, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { viewModel.openThread.collect { navigator.shell.replaceTop(it, firstMessage = true) } }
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
    FondationPage(
        modifier,
        onBack = if (root) null else navigator::back,
        leading = {
            if (root && !LocalTablet.current) AccountButton { navigator.shell.setListOpen(true) }
        },
        bottom = {
            Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(4.dp), Alignment.CenterHorizontally) {
                connectionLine(connection)?.let { (tone, text) -> StatusCapsule(tone, text) }
                state.notice?.let { Text(it, Modifier.padding(horizontal = 24.dp), style = Type.scaled(13), color = Fondation.colors.muted) }
                if (state.projects.isEmpty()) {
                    Text(
                        "No project yet. Open Fondation on your computer to add one.", Modifier.padding(horizontal = 24.dp),
                        style = Type.scaled(13), color = Fondation.colors.muted,
                    )
                } else {
                    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp), Arrangement.spacedBy(8.dp)) {
                        state.projects.forEach { p -> Chip(p.name, { viewModel.onProject(p.id); navigator.shell.setHomeProject(p.id) }, selected = p.id == state.selectedProjectId) }
                    }
                }
                state.error?.let { Text(errorText(it), Modifier.padding(horizontal = 24.dp), style = Type.scaled(13), color = Fondation.colors.danger) }
                Composer(
                    state.draft, state.sending, running = false, viewModel::onDraft, viewModel::send, onStop = {},
                    canSend = state.selectedProjectId != null, focus = focus,
                )
            }
        },
    ) { padding ->
        val context = LocalContext.current
        val text = remember { greeting(context) }
        // A little above the middle when no keyboard takes the lower half.
        Box(Modifier.fillMaxSize().padding(padding).padding(bottom = if (typing) 0.dp else 56.dp), Alignment.Center) { Greeting(text, typing) }
    }
}

@Composable
private fun AccountButton(onClick: () -> Unit) {
    val label = stringResource(R.string.tab_chats)
    Box(Modifier.size(Dimens.roundButton).pressable(onClick).glass(Shapes.capsule).semantics { contentDescription = label }, Alignment.Center) { AccountBubble() }
}

/** The connect area turns this into its own states; only a trouble shows here. */
private fun connectionLine(c: ConnectionState): Pair<CapsuleTone, String>? = when (c) {
    ConnectionState.ONLINE -> null
    ConnectionState.CONNECTING -> CapsuleTone.Progress to "Connecting..."
    ConnectionState.REVOKED -> CapsuleTone.Failure to "Device removed, pair again"
    ConnectionState.SIGN_IN_REQUIRED -> CapsuleTone.Failure to "Sign-in required"
    else -> CapsuleTone.Failure to "Offline"
}

private fun greeting(context: Context): String {
    val now = LocalDateTime.now()
    val device = Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME).orEmpty()
    return newChatGreeting(now.dayOfYear.toUInt(), now.hour.toUInt(), greetingFirstName(null, device))
}

private fun errorText(e: UiError): String = when (e) {
    UiError.Network -> "Could not reach your computer. Try again."
    UiError.Unauthorized, UiError.Revoked -> "This device is no longer allowed. Pair it again."
    is UiError.Server -> "The server answered an error (${e.code}). ${e.detail}"
    is UiError.Other -> e.userText()
    else -> "Something went wrong. Try again."
}
