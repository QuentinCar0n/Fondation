package app.fondation.android.ui.pairing

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.data.UiError

@Composable
fun PairingScreen(
    viewModel: PairingViewModel,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
    notice: String? = null,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    LaunchedEffect(state) { if (state == PairingState.Done) onDone() }

    val context = LocalContext.current
    var cameraGranted by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED,
        )
    }
    val askCamera = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { cameraGranted = it }
    LaunchedEffect(Unit) { if (!cameraGranted) askCamera.launch(Manifest.permission.CAMERA) }

    var pasted by rememberSaveable { mutableStateOf("") }
    val busy = state is PairingState.Working || state is PairingState.WaitingApproval ||
        state is PairingState.WaitingDeviceApproval

    Column(
        modifier.fillMaxSize().safeDrawingPadding().imePadding().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text("Pair with your computer", style = MaterialTheme.typography.headlineMedium)
        notice?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        Text("Scan the pairing code shown by Fondation on your computer.")
        if (cameraGranted) {
            QrScanner(onLink = { if (!busy && state !is PairingState.Done) viewModel.onLink(it) }, modifier = Modifier.fillMaxWidth().height(280.dp))
        } else {
            Text("Allow camera access to scan the code, or paste the link below.")
            Button(onClick = { askCamera.launch(Manifest.permission.CAMERA) }) { Text("Allow camera") }
        }
        OutlinedTextField(
            value = pasted, onValueChange = { pasted = it }, singleLine = true,
            label = { Text("Or paste the pairing link") },
            placeholder = { Text("fondation://pair?...") },
            modifier = Modifier.fillMaxWidth(),
        )
        Button(onClick = { viewModel.onCode(pasted) }, enabled = !busy && pasted.isNotBlank()) { Text("Pair") }

        when (val s = state) {
            PairingState.Working -> CircularProgressIndicator()
            is PairingState.WaitingApproval -> {
                Text("Approve this device on your computer. It shows the code:")
                Text(s.verificationCode, style = MaterialTheme.typography.displaySmall)
            }
            is PairingState.WaitingDeviceApproval -> {
                Text("Approve this device in Fondation on a device already signed in to your account.")
                s.approvalCode?.let {
                    Text("It shows the code:")
                    Text(it, style = MaterialTheme.typography.displaySmall)
                }
                CircularProgressIndicator()
                Button(onClick = viewModel::onCheckApproval) { Text("I approved it, continue") }
            }
            is PairingState.Failed -> Text(message(s.error), color = MaterialTheme.colorScheme.error)
            is PairingState.ChooseMachine -> s.error?.let { Text(message(it), color = MaterialTheme.colorScheme.error) }
            else -> {}
        }
        if (state !is PairingState.WaitingDeviceApproval) {
            ConnectSignIn(state, !busy, viewModel::onEmail, viewModel::onEmailCode, viewModel::onMachine)
        }
        Text(
            "Notifications on this phone need Fondation Connect. A device paired on the local network only gets no push.",
            style = MaterialTheme.typography.bodySmall,
        )
    }
}

private fun message(error: UiError): String = when (error) {
    UiError.Network -> "Could not reach the server. Check your connection and try again."
    UiError.Unauthorized -> "The code or link was refused."
    UiError.Revoked -> "This device was removed. Pair it again."
    is UiError.Other -> if (error.detail == "timeout") "Nobody approved this device in time. Try again." else error.detail
    is UiError.Server -> "The server answered an error (${error.code}). ${error.detail}"
    is UiError.Trust -> "Could not verify the server identity. ${error.detail}"
    else -> "Something went wrong. Try again."
}
