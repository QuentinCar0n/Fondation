package app.fondation.android.ui.machine

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.data.UiError
import uniffi.fondation_client_core.ConnectionState

@Composable
fun MachineScreen(
    viewModel: MachineViewModel,
    onBack: () -> Unit,
    onNavigate: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    LaunchedEffect(viewModel) { viewModel.navigate.collect(onNavigate) }

    Column(modifier.fillMaxSize().safeDrawingPadding().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        TextButton(onClick = onBack) { Text("Back") }
        Text("Machine", style = MaterialTheme.typography.headlineMedium)
        Text(state.machineName ?: "Unknown computer", style = MaterialTheme.typography.titleMedium)
        Text(connectionText(state.connection))
        Text(if (state.signedIn) "Signed in with Fondation Connect" else "Paired locally, no account")
        Text(
            if (state.signedIn) "Notifications come through Fondation Connect."
            else "Sign in with Fondation Connect to get notifications on this phone.",
            style = MaterialTheme.typography.bodySmall,
        )
        state.error?.let { Text(errorText(it), color = MaterialTheme.colorScheme.error) }
        if (state.signedIn) {
            Button(onClick = viewModel::signOut) { Text("Sign out") }
        }
    }
}

private fun connectionText(c: ConnectionState): String = when (c) {
    ConnectionState.ONLINE -> "Connected"
    ConnectionState.CONNECTING -> "Connecting..."
    ConnectionState.OFFLINE -> "Offline"
    ConnectionState.REVOKED -> "Device removed"
    ConnectionState.INCOMPATIBLE -> "Incompatible version"
    ConnectionState.SIGN_IN_REQUIRED -> "Sign-in required"
    ConnectionState.ACCOUNT_ROOT_CHANGED -> "Account changed"
}

private fun errorText(e: UiError): String = when (e) {
    UiError.Network -> "Could not reach the service. Try again."
    is UiError.Other -> e.detail
    else -> "Could not sign out. Try again."
}
