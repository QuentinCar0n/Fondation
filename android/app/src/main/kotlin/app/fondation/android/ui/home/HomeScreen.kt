package app.fondation.android.ui.home

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Button
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.data.UiError
import app.fondation.android.data.userText
import uniffi.fondation_client_core.ConnectionState

@Composable
fun HomeScreen(
    viewModel: HomeViewModel,
    onOpenThread: (String) -> Unit,
    onOpenChats: () -> Unit,
    onOpenMachine: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val connection by viewModel.connection.collectAsStateWithLifecycle()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(viewModel, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { viewModel.openThread.collect(onOpenThread) }
    }

    // safeDrawing includes the keyboard: the form moves up instead of going under it.
    Box(modifier.fillMaxSize().safeDrawingPadding().padding(16.dp)) {
        Row(Modifier.fillMaxWidth().align(Alignment.TopStart), verticalAlignment = Alignment.CenterVertically) {
            Text(connectionLabel(connection), style = MaterialTheme.typography.labelMedium, modifier = Modifier.weight(1f))
            TextButton(onClick = onOpenMachine) { Text("Machine") }
            Surface(
                onClick = onOpenChats,
                shape = CircleShape,
                color = MaterialTheme.colorScheme.primaryContainer,
                modifier = Modifier.size(40.dp),
            ) {
                Box(contentAlignment = Alignment.Center) { Text("F", style = MaterialTheme.typography.titleMedium) }
            }
        }
        Column(
            Modifier.align(Alignment.Center).fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text("What should we work on?", style = MaterialTheme.typography.headlineMedium)
            if (state.projects.isEmpty()) {
                Text("No project yet. Open Fondation on your computer to add one.")
            } else {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    state.projects.forEach { p ->
                        FilterChip(
                            selected = p.id == state.selectedProjectId,
                            onClick = { viewModel.onProject(p.id) },
                            label = { Text(p.name) },
                        )
                    }
                }
            }
            OutlinedTextField(
                value = state.draft,
                onValueChange = viewModel::onDraft,
                label = { Text("Message") },
                minLines = 2,
                maxLines = 6,
                modifier = Modifier.fillMaxWidth(),
            )
            state.error?.let { Text(errorText(it), color = MaterialTheme.colorScheme.error) }
            Button(
                onClick = viewModel::send,
                enabled = !state.sending && state.draft.isNotBlank() && state.selectedProjectId != null,
                modifier = Modifier.align(Alignment.End),
            ) { Text(if (state.sending) "Sending..." else "Send") }
        }
    }
}

private fun connectionLabel(c: ConnectionState): String = when (c) {
    ConnectionState.ONLINE -> "Connected"
    ConnectionState.CONNECTING -> "Connecting..."
    ConnectionState.REVOKED -> "Device removed, pair again"
    ConnectionState.SIGN_IN_REQUIRED -> "Sign-in required"
    else -> "Offline"
}

private fun errorText(e: UiError): String = when (e) {
    UiError.Network -> "Could not reach your computer. Try again."
    UiError.Unauthorized, UiError.Revoked -> "This device is no longer allowed. Pair it again."
    is UiError.Server -> "The server answered an error (${e.code}). ${e.detail}"
    is UiError.Other -> e.userText()
    else -> "Something went wrong. Try again."
}
